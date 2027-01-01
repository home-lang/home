// Native POSIX socket layer for `node:net`, `node:dgram`, `Bun.listen`,
// `Bun.connect`, and `Bun.udpSocket` in `home run`, `home eval`, `home test`
// and packaged apps. Active only when `globalThis.__home_tool_sockets` is
// installed, so `home run-profile` stays untouched.
globalThis.__home_tool_install_net_dgram = function(builtins, isAppMode) {
  'use strict';
  const native = globalThis.__home_tool_sockets;
  if (!native) return;
  delete globalThis.__home_tool_sockets;
  globalThis.__home_tool_ipc_sockets = native;

  const { EventEmitter } = builtins.events;
  const { Duplex } = builtins.stream;
  const Buffer = globalThis.Buffer;

  const isLinuxPlatform = Boolean(globalThis.process && globalThis.process.platform === 'linux');
  const ERRNO_NAMES = isLinuxPlatform ? {
    1: 'EPERM', 2: 'ENOENT', 9: 'EBADF', 11: 'EAGAIN', 13: 'EACCES', 22: 'EINVAL',
    32: 'EPIPE', 88: 'ENOTSOCK', 90: 'EMSGSIZE', 92: 'ENOPROTOOPT', 95: 'EOPNOTSUPP',
    97: 'EAFNOSUPPORT', 98: 'EADDRINUSE', 99: 'EADDRNOTAVAIL', 100: 'ENETDOWN',
    101: 'ENETUNREACH', 103: 'ECONNABORTED', 104: 'ECONNRESET', 105: 'ENOBUFS',
    106: 'EISCONN', 107: 'ENOTCONN', 110: 'ETIMEDOUT', 111: 'ECONNREFUSED',
    112: 'EHOSTDOWN', 113: 'EHOSTUNREACH', 115: 'EINPROGRESS',
  } : {
    1: 'EPERM', 2: 'ENOENT', 9: 'EBADF', 13: 'EACCES', 22: 'EINVAL',
    32: 'EPIPE', 35: 'EAGAIN', 36: 'EINPROGRESS', 38: 'ENOTSOCK', 40: 'EMSGSIZE',
    42: 'ENOPROTOOPT', 45: 'EOPNOTSUPP', 47: 'EAFNOSUPPORT', 48: 'EADDRINUSE',
    49: 'EADDRNOTAVAIL', 50: 'ENETDOWN', 51: 'ENETUNREACH', 53: 'ECONNABORTED',
    54: 'ECONNRESET', 55: 'ENOBUFS', 56: 'EISCONN', 57: 'ENOTCONN',
    60: 'ETIMEDOUT', 61: 'ECONNREFUSED', 64: 'EHOSTDOWN', 65: 'EHOSTUNREACH',
  };

  function makeSysError(codeOrErrno, syscall, extra) {
    let code = typeof codeOrErrno === 'string'
      ? codeOrErrno
      : (typeof native.errnoName === 'function'
        ? native.errnoName(Math.abs(codeOrErrno))
        : (ERRNO_NAMES[Math.abs(codeOrErrno)] || 'EIO'));
    let errno = typeof codeOrErrno === 'number' ? (codeOrErrno < 0 ? codeOrErrno : -codeOrErrno) : -1;
    const msg = extra && extra.address !== undefined
      ? `${syscall} ${code} ${extra.address}${extra.port !== undefined ? ':' + extra.port : ''}`
      : `${syscall} ${code}`;
    const err = new Error(msg);
    err.errno = errno;
    err.code = code;
    err.syscall = syscall;
    if (extra) Object.assign(err, extra);
    return err;
  }

  function makeNodeError(code, message, Ctor = Error) {
    const err = new Ctor(message);
    err.code = code;
    return err;
  }

  function makeAbortError(reason) {
    const err = reason !== undefined
      ? new Error('The operation was aborted', { cause: reason })
      : new Error('The operation was aborted');
    err.name = 'AbortError';
    err.code = 'ABORT_ERR';
    return err;
  }

  const normalizedArgsSymbol = Symbol('normalizedArgs');
  function normalizeArgs(args) {
    let arr;
    if (!args || args.length === 0) {
      arr = [{}, null];
      arr[normalizedArgsSymbol] = true;
      return arr;
    }
    const arg0 = args[0];
    let options = {};
    if (typeof arg0 === 'object' && arg0 !== null) {
      options = arg0;
    } else if (typeof arg0 === 'string' && arg0.trim() !== '' && isNaN(Number(arg0))) {
      options.path = arg0;
    } else {
      options.port = arg0;
      if (args.length > 1 && typeof args[1] === 'string') {
        options.host = args[1];
      }
    }
    const cb = args[args.length - 1];
    arr = typeof cb !== 'function' ? [options, null] : [options, cb];
    arr[normalizedArgsSymbol] = true;
    return arr;
  }

  function parseJson(raw) {
    if (typeof raw !== 'string') return null;
    try { return JSON.parse(raw); } catch { return null; }
  }

  function fmtNetReceived(val) {
    if (val === undefined) return ' Received undefined';
    if (val === null) return ' Received null';
    if (typeof val === 'string') return ` Received type string ('${val}')`;
    if (typeof val === 'number' || typeof val === 'boolean' || typeof val === 'bigint') return ` Received type ${typeof val} (${typeof val === 'bigint' ? `${val}n` : val})`;
    if (typeof val === 'symbol') return ` Received type symbol (${String(val)})`;
    if (Array.isArray(val)) return ' Received an instance of Array';
    return ` Received an instance of ${(val && val.constructor && val.constructor.name) || 'Object'}`;
  }

  function validatePort(port, name = 'port', allowZero = true) {
    const cmp = allowZero ? '>= 0' : '> 0';
    if (typeof port !== 'number' && typeof port !== 'string') {
      throw makeNodeError('ERR_SOCKET_BAD_PORT', `${name} should be ${cmp} and < 65536. Received ${port}.`, RangeError);
    }
    const n = typeof port === 'string' ? (port.trim() === '' ? NaN : Number(port)) : port;
    if (!Number.isInteger(n) || n < (allowZero ? 0 : 1) || n > 65535) {
      throw makeNodeError('ERR_SOCKET_BAD_PORT', `${name} should be ${cmp} and < 65536. Received ${port}.`, RangeError);
    }
    return n;
  }

  function toBytes(chunk, encoding) {
    if (Buffer.isBuffer(chunk) || chunk instanceof Uint8Array) {
      return chunk.byteOffset > 0 ? new Uint8Array(chunk) : chunk;
    }
    if (ArrayBuffer.isView(chunk)) {
      const view = new Uint8Array(chunk.buffer, chunk.byteOffset, chunk.byteLength);
      return chunk.byteOffset > 0 ? new Uint8Array(view) : view;
    }
    if (chunk instanceof ArrayBuffer) return new Uint8Array(chunk);
    if (typeof chunk === 'string') {
      const fn = globalThis.__home_tool_buf_from_str;
      if (typeof fn === 'function') {
        if (!encoding || encoding === 'utf8' || encoding === 'utf-8') {
          const u8 = fn(chunk, 0);
          if (u8) return u8;
        } else if (encoding === 'latin1' || encoding === 'binary') {
          const u8 = fn(chunk, 5);
          if (u8) return u8;
        }
      }
      return Buffer.from(chunk, encoding || 'utf8');
    }
    throw makeNodeError('ERR_INVALID_ARG_TYPE', 'The "chunk" argument must be of type string or an instance of Buffer or Uint8Array.', TypeError);
  }

  // ---- Shared non-blocking poll loop ----
  const registry = new Map(); // fd -> { fd, kind, refd, wantOut, onPoll }
  const activeNetSockets = new Set();
  const pendingPeerResets = new Map(); // "localPort:remotePort" -> expireTs
  let pollTimer = null;
  let burstScheduled = false;

  let pollEntries = [];
  let pollCap = 16;
  let pollFds = new Int32Array(pollCap);
  let pollWantOut = new Uint8Array(pollCap);
  let pollRevents = new Uint8Array(pollCap);
  let lastSyncedCount = -1;
  let hostFdsDirty = true;

  function ensurePollCapacity(n) {
    if (n > pollCap) {
      while (pollCap < n) pollCap *= 2;
      pollFds = new Int32Array(pollCap);
      pollWantOut = new Uint8Array(pollCap);
      pollRevents = new Uint8Array(pollCap);
    }
  }

  // Fills in what to wait for: bit 0 for room to write, bit 1 when nothing may be read. An entry that waits for
  // nothing is left out, since the poll would keep reporting what nobody takes.
  function setInterest(idx, entry) {
    const out = entry.wantOut();
    const into = entry.wantIn === undefined || entry.wantIn();
    pollFds[idx] = into || out ? entry.fd : -1;
    pollWantOut[idx] = (out ? 1 : 0) | (into ? 0 : 2);
  }

  function syncHostFds(force) {
    if (typeof native.syncHostPoll !== 'function') return;
    const n = registry.size;
    if (!force && !hostFdsDirty && n === lastSyncedCount) return;
    if (n === 0) {
      if (lastSyncedCount !== 0) native.syncHostPoll(pollFds, pollWantOut, 0);
      lastSyncedCount = 0;
      hostFdsDirty = false;
      return;
    }
    ensurePollCapacity(n);
    let idx = 0;
    let changed = hostFdsDirty || n !== lastSyncedCount;
    for (const entry of registry.values()) {
      const fd = pollFds[idx], wo = pollWantOut[idx];
      setInterest(idx, entry);
      if (pollFds[idx] !== fd || pollWantOut[idx] !== wo) changed = true;
      idx++;
    }
    if (changed) {
      native.syncHostPoll(pollFds, pollWantOut, n);
      lastSyncedCount = n;
    }
    hostFdsDirty = false;
  }

  function syncTimerRef() {
    if (globalThis.__home_tool_net_host_integrated) {
      if (pollTimer !== null) {
        clearInterval(pollTimer);
        pollTimer = null;
      }
      syncHostFds(false);
      return;
    }
    if (registry.size === 0) {
      if (pollTimer !== null) {
        clearInterval(pollTimer);
        pollTimer = null;
      }
      return;
    }
    if (pollTimer === null) {
      pollTimer = setInterval(pumpOnce, 2);
    }
    let anyRefd = false;
    for (const entry of registry.values()) {
      if (entry.refd) { anyRefd = true; break; }
    }
    if (anyRefd) {
      if (typeof pollTimer.ref === 'function') pollTimer.ref();
    } else {
      if (typeof pollTimer.unref === 'function') pollTimer.unref();
    }
  }

  function registerFd(entry) {
    if (entry.fd < 0) return;
    registry.set(entry.fd, entry);
    hostFdsDirty = true;
    syncTimerRef();
    scheduleBurst();
  }

  function unregisterFd(fd) {
    if (fd < 0) return;
    registry.delete(fd);
    hostFdsDirty = true;
    syncTimerRef();
  }

  let burstStreak = 0;
  function scheduleBurst() {
    if (globalThis.__home_tool_net_host_integrated) {
      hostFdsDirty = true;
      syncHostFds(false);
      return;
    }
    if (burstScheduled || registry.size === 0) return;
    burstScheduled = true;
    const run = () => {
      burstScheduled = false;
      pumpOnce();
    };
    if (typeof setImmediate === 'function' && burstStreak < 32) {
      burstStreak++;
      const im = setImmediate(run);
      if (im && typeof im.unref === 'function') im.unref();
    } else {
      burstStreak = 0;
      const t = setTimeout(run, 0);
      if (t && typeof t.unref === 'function') t.unref();
    }
  }

  // Sockets the last poll found ready. The loop runs promise jobs when a call
  // returns, so each call handles one read and says whether more are waiting.
  const ready = [];
  let readyIndex = 0;

  function pollReady() {
    const n = registry.size;
    ensurePollCapacity(n);
    let idx = 0;
    for (const entry of registry.values()) {
      pollEntries[idx] = entry;
      setInterest(idx, entry);
      idx++;
    }
    const revents = native.poll(pollFds, pollWantOut, 0, pollRevents, n);
    if (revents) {
      for (let i = 0; i < n; i++) {
        if (revents[i] !== 0) ready.push({ entry: pollEntries[i], fd: pollFds[i], mask: revents[i], reads: 1 });
      }
    }
    pollEntries.length = 0;
  }

  // Bit 0: something keeps the loop alive. Bit 1: work was done. Bit 2: call again.
  function pumpOnceInternal() {
    if (readyIndex >= ready.length) {
      ready.length = 0;
      readyIndex = 0;
      if (registry.size > 0) pollReady();
    }
    let worked = false;
    while (readyIndex < ready.length && !worked) {
      const item = ready[readyIndex];
      let again = false;
      // An earlier callback may have closed it, and its number may be in use again.
      if (item.entry.fd === item.fd && registry.get(item.fd) === item.entry) {
        worked = true;
        try {
          again = item.entry.onPoll(item.mask) === true && item.reads++ < 16;
        } catch (err) {
          setTimeout(() => { throw err; }, 0);
        }
      }
      if (!again) readyIndex++;
    }
    const more = readyIndex < ready.length;
    if (registry.size === 0 && !more) {
      syncTimerRef();
      return worked ? 2 : 0;
    }
    let anyRefd = false;
    for (const entry of registry.values()) {
      if (entry.refd) { anyRefd = true; break; }
    }
    if (globalThis.__home_tool_net_host_integrated) {
      if (worked || hostFdsDirty || registry.size !== lastSyncedCount) syncHostFds(false);
    } else if (more) {
      setImmediate(pumpOnceInternal);
    } else if (worked) {
      scheduleBurst();
    } else {
      burstStreak = 0;
    }
    return (anyRefd ? 1 : 0) | (worked ? 2 : 0) | (more ? 4 : 0);
  }

  function pumpOnce() {
    // A chain of immediates is already working through the last poll.
    if (readyIndex < ready.length) return;
    pumpOnceInternal();
  }

  globalThis.__home_tool_net_pump = pumpOnceInternal;
  globalThis.__home_tool_net_sync_host_mode = syncTimerRef;

  if (typeof native.fdRead === 'function') {
    globalThis.__home_tool_create_fd_stream = function createFdReadStream(fd) {
      let closed = false;
      let pulling = false;
      let registered = false;
      let controller = null;
      let resolvePull = null;

      function settlePull() {
        if (resolvePull) {
          const resolve = resolvePull;
          resolvePull = null;
          resolve();
        }
      }

      function cleanup() {
        if (closed) return;
        closed = true;
        pulling = false;
        if (registered) {
          registered = false;
          if (registry.get(fd) === entry) unregisterFd(fd);
        }
        settlePull();
      }

      function stepRead() {
        if (closed || !controller) return true;
        const r = native.fdRead(fd, 65536);
        if (r instanceof Uint8Array) {
          pulling = false;
          if (registered) {
            hostFdsDirty = true;
            syncTimerRef();
          }
          controller.enqueue(r);
          settlePull();
          return true;
        }
        if (r === 0) {
          const c = controller;
          cleanup();
          c.close();
          return true;
        }
        if (r === null) {
          return false;
        }
        const c = controller;
        const err = makeSysError(r, 'read');
        cleanup();
        c.error(err);
        return true;
      }

      const entry = {
        fd,
        kind: 'fd-stream',
        get refd() { return !closed && pulling; },
        wantIn() { return !closed && pulling; },
        wantOut() { return false; },
        onPoll(mask) {
          if (closed || !pulling || !controller) return false;
          if ((mask & 4) !== 0) {
            if (!stepRead()) {
              const c = controller;
              const err = makeSysError(-9, 'read');
              cleanup();
              c.error(err);
            }
            return false;
          }
          stepRead();
          return false;
        },
      };

      return new globalThis.ReadableStream({
        start(c) {
          controller = c;
        },
        pull(c) {
          controller = c;
          if (closed) return;
          if (stepRead()) return;
          pulling = true;
          if (!registered) {
            registered = true;
            registerFd(entry);
          } else {
            hostFdsDirty = true;
            syncTimerRef();
          }
          return new Promise((resolve) => {
            resolvePull = resolve;
          });
        },
        cancel() {
          cleanup();
        },
      }, { highWaterMark: 0 });
    };
  }

  // ---- node:net ----
  const sharedAutoSelect = globalThis.__home_net_autoselect || { family: true, timeout: 500, initialized: false };
  if (!sharedAutoSelect.initialized) {
    sharedAutoSelect.initialized = true;
    if (globalThis.process && Array.isArray(globalThis.process.execArgv)) {
      const ea = globalThis.process.execArgv;
      for (let i = 0; i < ea.length; i++) {
        const arg = ea[i];
        if (arg === '--no-network-family-autoselection') sharedAutoSelect.family = false;
        else if (arg === '--network-family-autoselection') sharedAutoSelect.family = true;
        else if (arg.startsWith('--network-family-autoselection-attempt-timeout=')) {
          const ms = Number(arg.slice('--network-family-autoselection-attempt-timeout='.length));
          if (Number.isInteger(ms) && ms > 0) sharedAutoSelect.timeout = ms;
        }
      }
    }
  }
  let defaultAutoSelectFamily = sharedAutoSelect.family;
  let defaultAutoSelectFamilyAttemptTimeout = sharedAutoSelect.timeout;

  function _getAls() {
    const m = builtins && (builtins['node:async_hooks'] || builtins.async_hooks);
    return m && m.AsyncLocalStorage;
  }
  function _alsSnap() {
    const a = _getAls();
    return (a && typeof a._hasActiveContext === 'function' && a._hasActiveContext()) ? a.snapshot() : null;
  }
  function _alsBind(fn) {
    if (typeof fn !== 'function') return fn;
    const a = _getAls();
    return (a && typeof a._hasActiveContext === 'function' && a._hasActiveContext()) ? a.bind(fn) : fn;
  }
  // Node hands a socket's options (host, port, signal, ...) to its stream too.
  // The stream of a packaged app refuses names it does not know.
  const APP_STREAM_OPTIONS = ['allowHalfOpen', 'highWaterMark', 'readableHighWaterMark', 'writableHighWaterMark'];
  function streamOptions(opts) {
    if (!isAppMode) return opts.signal !== undefined ? Object.assign({}, opts, { signal: undefined }) : opts;
    const known = {};
    for (const key of APP_STREAM_OPTIONS)
      if (opts[key] !== undefined) known[key] = opts[key];
    return known;
  }

  class NetSocket extends Duplex {
    constructor(options) {
      const opts = options && typeof options === 'object' && !Array.isArray(options) ? options : {};
      for (const k of ['objectMode', 'readableObjectMode', 'writableObjectMode']) {
        if (opts[k]) {
          throw makeNodeError('ERR_INVALID_ARG_VALUE', `The property 'options.${k}' is not supported. Received ${opts[k]}`, TypeError);
        }
      }
      if (opts.fd !== undefined) {
        if (typeof opts.fd !== 'number') {
          throw makeNodeError('ERR_INVALID_ARG_TYPE', `The "options.fd" property must be of type number.${fmtNetReceived(opts.fd)}`, TypeError);
        }
        if (!Number.isInteger(opts.fd) || opts.fd < 0) {
          throw makeNodeError('ERR_OUT_OF_RANGE', `The value of "options.fd" is out of range. Received ${opts.fd}`, RangeError);
        }
      }
      super(streamOptions(opts));
      this._fd = -1;
      this._handle = (opts && opts.handle) || null;
      this._refd = true;
      this._paused = false;
      this._explicitResumed = false;
      this._encoding = null;
      this._startedReading = false;
      this._endPending = false;
      this._handleClosed = false;
      this._readChunks = [];
      this._readByteLen = 0;
      this._writeQueue = [];
      this._writeQueueHead = 0;
      this._hungUp = null;
      this._writeOffset = 0;
      this._writeQueueBytes = 0;
      this._wantEnd = false;
      this._shutdownSent = false;
      this._hadError = false;
      this._server = null;
      this._timeoutMs = 0;
      this._timeoutTimer = null;
      this._noDelayApplied = Boolean(opts && opts.noDelay);
      this._pendingNoDelay = opts.noDelay !== undefined ? Boolean(opts.noDelay) : undefined;
      this._pendingKeepAlive = opts.keepAlive !== undefined ? Boolean(opts.keepAlive) : undefined;
      this._decoder = null;
      this._corked = 0;
      this._pipes = [];
      this._needDrain = false;
      this._readableHighWaterMark = typeof opts.readableHighWaterMark === 'number'
        ? opts.readableHighWaterMark
        : (typeof opts.highWaterMark === 'number' ? opts.highWaterMark : 16384);
      this._writableHighWaterMark = typeof opts.writableHighWaterMark === 'number'
        ? opts.writableHighWaterMark
        : (typeof opts.highWaterMark === 'number' ? opts.highWaterMark : 16384);

      this._destroyed = false;
      this._readableEnded = false;
      this._writableEnded = false;
      this._writableFinished = false;
      this._error = null;

      this.connecting = false;
      this.pending = true;
      this.allowHalfOpen = Boolean(opts.allowHalfOpen);
      if (!this.allowHalfOpen) {
        this.on('end', function onReadableStreamEnd() {
          if (!this.allowHalfOpen && !this._writableEnded && !this._destroyed) {
            const sched = (globalThis.process && typeof globalThis.process.nextTick === 'function')
              ? globalThis.process.nextTick
              : queueMicrotask;
            sched(() => {
              if (!this._destroyed && !this._writableEnded) this.end();
            });
          }
        });
      }
      this.bytesRead = 0;
      this._bytesWritten = 0;
      this.localAddress = undefined;
      this.localPort = undefined;
      this.localFamily = undefined;
      this._remoteAddress = undefined;
      this._remotePort = undefined;
      this._remoteFamily = undefined;
      this.autoSelectFamilyAttemptedAddresses = undefined;

      this._isStdioFd = false;
      this._isAdoptedFileFd = false;
      if (typeof opts.fd === 'number' && opts.fd >= 0) {
        if (opts.fd <= 2) {
          this._isStdioFd = true;
          this._fd = opts.fd;
          this.pending = false;
          this.connecting = false;
        } else if (opts.writable === true || opts.readable === true) {
          const fsMod = builtins.fs || builtins['node:fs'];
          let st = null;
          if (fsMod && typeof fsMod.fstatSync === 'function') {
            try { st = fsMod.fstatSync(opts.fd); } catch { st = null; }
          }
          if (!st) {
            throw makeNodeError('ERR_INVALID_FD_TYPE', 'Unsupported fd type: UNKNOWN');
          }
          if (typeof st.isFile === 'function' && st.isFile()) {
            this._isStdioFd = true;
            this._isAdoptedFileFd = true;
            this._fd = opts.fd;
            this.pending = false;
            this.connecting = false;
            if (opts.readable === false) this._readableEnded = true;
          } else {
            this._attachFd(opts.fd, {});
          }
        } else {
          const fsMod = builtins.fs || builtins['node:fs'];
          let st = null;
          if (fsMod && typeof fsMod.fstatSync === 'function') {
            try { st = fsMod.fstatSync(opts.fd); } catch { st = null; }
          }
          if (st && !(typeof st.isFile === 'function' && st.isFile())) {
            this._attachFd(opts.fd, {});
          } else {
            this._fd = opts.fd;
            this.pending = false;
            this.connecting = false;
          }
        }
      }
      this._alsSnap = _alsSnap();
      this._aborted = false;
      this._signal = null;
      this._onSignalAbort = null;
      this._onread = (opts.onread && typeof opts.onread === 'object') ? opts.onread : null;
      if (opts.signal !== undefined) {
        this._attachAbortSignal(opts.signal);
      }
    }

    _attachAbortSignal(signal) {
      if (signal === null || typeof signal !== 'object' || typeof signal.aborted !== 'boolean' || typeof signal.addEventListener !== 'function') {
        const desc = signal === null ? 'null' : `type ${typeof signal} (${String(signal)})`;
        throw makeNodeError('ERR_INVALID_ARG_TYPE', `The "signal" argument must be an instance of AbortSignal. Received ${desc}`, TypeError);
      }
      if (this._signal === signal) return;
      if (this._signal && this._onSignalAbort) {
        try { this._signal.removeEventListener('abort', this._onSignalAbort); } catch {}
      }
      this._signal = signal;
      const onAbort = () => {
        if (!this._destroyed) this.destroy(makeAbortError(signal.reason));
      };
      this._onSignalAbort = onAbort;
      if (signal.aborted) {
        this._aborted = true;
        queueMicrotask(onAbort);
      } else {
        signal.addEventListener('abort', onAbort, { once: true });
      }
    }

    get destroyed() { return this._destroyed; }
    set destroyed(v) { this._destroyed = Boolean(v); }
    get readableEnded() { return this._readableEnded; }
    get writableEnded() { return this._writableEnded; }
    get writableFinished() { return this._writableFinished; }
    get readable() { return !this._destroyed && !this._readableEnded; }
    get writable() { return !this._destroyed && !this._writableEnded; }
    get closed() { return this._destroyed; }
    get errored() { return this._error; }

    get readyState() {
      if (this.connecting) return 'opening';
      if (this.destroyed || this._fd < 0) return 'closed';
      if (this.readableEnded && this.writableEnded) return 'closed';
      if (this.readableEnded) return 'writeOnly';
      if (this.writableEnded) return 'readOnly';
      return 'open';
    }

    get writableLength() {
      if (!Array.isArray(this._writeQueue)) return 0;
      return this._writeQueueBytes || 0;
    }

    get bytesWritten() {
      if (!Array.isArray(this._writeQueue)) return undefined;
      return (this._bytesWritten || 0) + this.writableLength;
    }
    set bytesWritten(v) {
      this._bytesWritten = Number(v) || 0;
    }
    get _bytesDispatched() {
      return this._bytesWritten || 0;
    }

    get bufferSize() {
      return this.writableLength;
    }

    get readableLength() {
      return this._readByteLen;
    }

    get remoteAddress() { return this.connecting ? undefined : this._remoteAddress; }
    set remoteAddress(v) { this._remoteAddress = v; }
    get remoteFamily() { return this.connecting ? undefined : this._remoteFamily; }
    set remoteFamily(v) { this._remoteFamily = v; }
    get remotePort() { return this.connecting ? undefined : this._remotePort; }
    set remotePort(v) { this._remotePort = v; }

    get readableHighWaterMark() {
      return typeof this._readableHighWaterMark === 'number' ? this._readableHighWaterMark : 16384;
    }

    get writableHighWaterMark() {
      return typeof this._writableHighWaterMark === 'number' ? this._writableHighWaterMark : 16384;
    }

    get writableCorked() {
      return this._corked;
    }

    get writableNeedDrain() {
      return Boolean(this._needDrain || this.writableLength >= this.writableHighWaterMark);
    }

    get readableAborted() {
      return Boolean(this._destroyed && !this._readableEnded);
    }

    get writableAborted() {
      return Boolean(this._destroyed && !this._writableFinished);
    }

    _onTimeout() {
      if (this._writeQueue && this._writeQueue.length > 0) return;
      this.emit('timeout');
    }

    _resetTimeout() {
      if (this._timeoutTimer !== null) {
        clearTimeout(this._timeoutTimer);
        this._timeoutTimer = null;
      }
      if (this._timeoutMs > 0 && !this.destroyed) {
        this._timeoutTimer = setTimeout(() => {
          this._timeoutTimer = null;
          this._onTimeout();
        }, this._timeoutMs);
        if (typeof this._timeoutTimer.unref === 'function') {
          this._timeoutTimer.unref();
        }
      }
    }

    _attachFd(fd, meta) {
      const self = this;
      this._fd = fd;
      this._handle = {
        fd,
        _socket: self,
        reading: true,
        get writeQueueSize() {
          return self._writeQueueBytes || 0;
        },
        close(cb) {
          self._closeNative(false);
          // The next write finds out.
          self._handleClosed = true;
          self._handle = this;
          if (typeof cb === 'function') queueMicrotask(cb);
        },
        ref() { self.ref(); },
        unref() { self.unref(); },
        setNoDelay(v) {
          if (self._fd >= 0) native.setOpt(self._fd, 'noDelay', v ? 1 : 0);
          return 0;
        },
        setKeepAlive(e, _d) {
          if (self._fd >= 0) native.setOpt(self._fd, 'keepAlive', e ? 1 : 0);
          return 0;
        },
      };
      this.pending = Boolean(this.connecting);
      if (meta.localAddress) this.localAddress = meta.localAddress;
      if (meta.localPort !== undefined) this.localPort = meta.localPort;
      if (meta.localFamily) this.localFamily = meta.localFamily;
      if (meta.remoteAddress) this.remoteAddress = meta.remoteAddress;
      if (meta.remotePort !== undefined) this.remotePort = meta.remotePort;
      if (meta.remoteFamily) this.remoteFamily = meta.remoteFamily;
      this._pendingNoDelay !== undefined && native.setOpt(fd, 'noDelay', this._pendingNoDelay ? 1 : 0);
      if (this._pendingKeepAlive !== undefined) native.setOpt(fd, 'keepAlive', this._pendingKeepAlive ? 1 : 0);
      activeNetSockets.add(this);
      builtins._activeNetSockets = activeNetSockets;
      if (this.localPort > 0 && this.remotePort > 0) {
        const pKey = `${this.localPort}:${this.remotePort}`;
        const exp = pendingPeerResets.get(pKey);
        if (exp !== undefined) {
          pendingPeerResets.delete(pKey);
          if (exp >= Date.now()) {
            this._peerReset = true;
            setImmediate(() => {
              if (!this._destroyed) this.destroy(makeSysError('ECONNRESET', 'read'));
            });
          }
        }
      }
      registerFd({
        fd,
        kind: 'tcp',
        get refd() {
          return self._refd && (!self._paused || self._wantsRead() || self.connecting || self._writeQueue.length > 0 || (self._wantEnd && !self._shutdownSent));
        },
        wantOut: () => self.connecting || self._writeQueue.length > 0 || (self._wantEnd && !self._shutdownSent),
        wantIn: () => self.connecting || self._wantsRead(),
        onPoll: (mask) => self._handlePoll(mask),
      });
      if (!this.connecting) this._startReading();
      this._resetTimeout();
    }

    /** Reading starts with the connection, unless it is paused by then. */
    _startReading() {
      if (!this._paused) this._startedReading = true;
    }

    /** As in Node, a pause stops what is handed out. The socket is still read, until as much waits as it may hold. */
    _wantsRead() {
      if (this._readableEnded || this._endPending) return false;
      if (!this._paused) return true;
      return this._startedReading && !this._pauseOnConnectLocked && !this._isStdioFd && !this._onread && this._readByteLen < this._readableHighWaterMark;
    }

    _finishReading() {
      this._readableEnded = true;
      this.emit('end');
      if (this._writableFinished) {
        const closeFn = () => { if (!this._destroyed) this._closeNative(false); };
        if (typeof setImmediate === 'function') setImmediate(closeFn);
        else queueMicrotask(closeFn);
      }
    }

    /** The peer has ended, and what it sent before has now been taken. */
    _endAfterReading() {
      if (!this._endPending || this._readChunks.length > 0) return;
      (globalThis.process?.nextTick ?? queueMicrotask)(() => {
        if (!this._endPending || this._destroyed || this._readChunks.length > 0) return;
        this._endPending = false;
        this._finishReading();
      });
    }

    _handlePoll(mask) {
      if (this.destroyed || this._fd < 0) return;

      // 1. Finish non-blocking connect
      if (this.connecting) {
        const st = native.checkConnect(this._fd);
        if (st === 0) return;
        if (st < 0) {
          const connErr = makeSysError(st, 'connect', { address: this._remoteAddress, port: this._remotePort });
          if (this._autoSelectState) {
            const state = this._autoSelectState;
            if (state.timer !== null) { clearTimeout(state.timer); state.timer = null; }
            if (state.remaining.length > 0) {
              const oldFd = this._fd;
              this._fd = -1;
              this._handle = null;
              if (oldFd >= 0) { unregisterFd(oldFd); native.close(oldFd); }
              state.errors.push(connErr);
              const next = state.remaining.shift();
              state.doNext(next.address, next.family, state.remaining, state.errors);
              return;
            }
            this._autoSelectState = null;
            this.connecting = false;
            if (state.errors.length > 0) {
              state.errors.push(connErr);
              const agg = typeof AggregateError === 'function' ? new AggregateError(state.errors, '') : connErr;
              agg.code = connErr.code;
              this.destroy(agg);
              return;
            }
          }
          this.connecting = false;
          this.destroy(connErr);
          return;
        }
        if (this._autoSelectState) {
          if (this._autoSelectState.timer !== null) {
            clearTimeout(this._autoSelectState.timer);
            this._autoSelectState.timer = null;
          }
          this._autoSelectState = null;
        }
        this.connecting = false;
        this.pending = Boolean(this.connecting);
        const addrInfo = parseJson(native.sockAddr(this._fd));
        if (addrInfo) {
          if (addrInfo.localAddress) this.localAddress = addrInfo.localAddress;
          if (addrInfo.localPort) this.localPort = addrInfo.localPort;
          if (addrInfo.localFamily) this.localFamily = addrInfo.localFamily;
          if (addrInfo.remoteAddress) this.remoteAddress = addrInfo.remoteAddress;
          if (addrInfo.remotePort) this.remotePort = addrInfo.remotePort;
          if (addrInfo.remoteFamily) this.remoteFamily = addrInfo.remoteFamily;
        }
        this._resetTimeout();
        this._emitPendingLocalLookup();
        this._applyConnectSocketOpts();
        this._recordNetConnectPerf();
        this.emit('connect');
        this.emit('ready');
        this._startReading();
      }

      // 2. Flush pending writes
      if (this._writeQueue.length > 0 || (this._wantEnd && !this._shutdownSent)) {
        this._flushWrites();
        if (this.destroyed || this._fd < 0) return;
      }

      // 3. Read incoming bytes
      if ((mask & (1 | 8 | 4)) !== 0 && this._wantsRead()) {
        if (this._explicitResumed && !this._onread && typeof native.discard === 'function' &&
            this.listenerCount('data') === 0 && this.listenerCount('readable') === 0) {
          const d = native.discard(this._fd);
          if (typeof d === 'number') {
            if (d > 0) {
              this.bytesRead += d;
              if (this._timeoutMs > 0 || this._timeoutTimer !== null) this._resetTimeout();
            } else if (d === 0) {
              if (this._peerReset) {
                this.destroy(makeSysError('ECONNRESET', 'read'));
              } else {
                hostFdsDirty = true;
                this._finishReading();
              }
            } else {
              this.destroy(makeSysError(d, 'read'));
            }
          }
          return;
        }
        do {
          const res = native.read(this._fd, 65536);
          if (res === null) break; // EAGAIN
          if (typeof res === 'number') {
            if (res === 0) {
              if (this._peerReset) {
                this.destroy(makeSysError('ECONNRESET', 'read'));
                break;
              }
              hostFdsDirty = true;
              if (this._paused && this._readChunks.length > 0) this._endPending = true;
              else this._finishReading();
              break;
            } else {
              // Negative errno
              if (res === -54) { // ECONNRESET
                this.destroy(makeSysError(res, 'read'));
              } else {
                this.destroy(makeSysError(res, 'read'));
              }
              break;
            }
          } else {
            const rlen = res.byteLength;
            this.bytesRead += rlen;
            if (this._timeoutMs > 0 || this._timeoutTimer !== null) this._resetTimeout();
            if (this._explicitResumed && !this._onread && this.listenerCount('data') === 0 && this.listenerCount('readable') === 0) {
              // Flowing mode via resume() with no data/readable listeners discards incoming bytes (Node.js Readable semantics).
              return rlen === 65536 && this._fd >= 0;
            }
            // res is a freshly allocated exclusive Uint8Array from native.read:
            // wrap it as a Buffer in-place instead of going through Buffer.from().
            Object.setPrototypeOf(res, Buffer.prototype);
            const buf = res;
            if (this._onread && typeof this._onread.callback === 'function') {
              let off = 0;
              while (off < rlen) {
                const target = typeof this._onread.buffer === 'function' ? this._onread.buffer() : this._onread.buffer;
                if (!target || typeof target.byteLength !== 'number' || target.byteLength <= 0) break;
                const take = Math.min(rlen - off, target.byteLength);
                target.set(buf.subarray(off, off + take), 0);
                off += take;
                const keepGoing = this._onread.callback(take, target);
                if (keepGoing === false) {
                  this._paused = true;
                  break;
                }
              }
            } else {
              const hasDataListener = !this._paused && this.listenerCount('data') > 0;
              const hasReadableListener = this.listenerCount('readable') > 0;
              if (hasDataListener && this._readChunks.length > 0) {
                this._readChunks.push(buf);
                this._readByteLen += rlen;
                this._drainReadChunksToData();
              } else if (hasDataListener) {
                const payload = this._encoding ? (this._decoder ? this._decoder.write(buf) : buf.toString(this._encoding)) : buf;
                if (payload !== '') {
                  const ahData = globalThis.__home_async_hooks_internal;
                  if (ahData && this._alsFrame) ahData.runWithScope(0, 0, this, this._alsFrame, () => { this.emit('data', payload); }, this, []);
                  else this.emit('data', payload);
                }
              } else if (hasReadableListener) {
                this._readChunks.push(buf);
                this._readByteLen += rlen;
                this.emit('readable');
              } else {
                // Buffer until a 'data' or 'readable' listener is attached
                this._readChunks.push(buf);
                this._readByteLen += rlen;
              }
            }
            // A short read has emptied the socket. After a full one, come back
            // for the rest once this chunk's promise jobs have run.
            if (this._paused) hostFdsDirty = true;
            return rlen === 65536 && !this.destroyed && this._fd >= 0 && this._wantsRead();
          }
        } while (false);
      }
    }

    _writeFailed(err) {
      if (err.code !== 'EPIPE' && err.code !== 'ECONNRESET') { this.destroy(err); return; }
      if (this._hungUp) return;
      // Not now: whoever writes does not expect to be handed anything.
      this._hungUp = err;
      (globalThis.process?.nextTick ?? queueMicrotask)(() => this._finishHungUp());
    }

    /** Nothing that waits to be written will be. */
    _queueFailed(err) {
      const waiting = this._writeQueue.slice(this._writeQueueHead);
      this._writeQueue.length = 0;
      this._writeQueueHead = 0;
      this._writeOffset = 0;
      this._writeQueueBytes = 0;
      for (const item of waiting) {
        if (item && typeof item.cb === 'function') item.cb(err);
      }
      this._writeFailed(err);
    }

    /** The peer is gone, but it may have said why, and that is still there to be read. */
    _finishHungUp() {
      // Until nothing more comes, for the reason itself is the last thing to be read.
      for (let had = -1; !this.destroyed && this._wantsRead() && !this._paused && this.bytesRead !== had;) {
        had = this.bytesRead;
        this._handlePoll(1);
      }
      if (!this.destroyed) this.destroy(this._hungUp);
    }

    _flushWrites() {
      if (this.destroyed || this._fd < 0 || this.connecting || this._corked > 0 || this._hungUp) return;
      if (this._flushingWrites) return;
      this._flushingWrites = true;
      try {
        const q = this._writeQueue;
        let flushedAny = false;
        while (this._writeQueueHead < q.length && !this.destroyed && this._fd >= 0 && !this.connecting && this._corked === 0) {
          const queuedCount = q.length - this._writeQueueHead;
          if (queuedCount >= 2 && typeof native.writev === 'function') {
            const batch = queuedCount > 32 ? 32 : queuedCount;
            const n = native.writev(this._fd, q, this._writeQueueHead, this._writeOffset, batch);
            if (n === null) break;
            if (n < 0) {
              this._queueFailed(makeSysError(n, 'write'));
              return;
            }
            if (n > 0) {
              this._bytesWritten += n;
              this._writeQueueBytes = Math.max(0, (this._writeQueueBytes || 0) - n);
              if (this._timeoutMs > 0 || this._timeoutTimer !== null) this._resetTimeout();
              let left = n;
              const doneCbs = [];
              while (left > 0 && this._writeQueueHead < q.length) {
                const cur = q[this._writeQueueHead];
                const curRem = cur.buf.byteLength - this._writeOffset;
                if (left >= curRem) {
                  left -= curRem;
                  q[this._writeQueueHead++] = null;
                  this._writeOffset = 0;
                  flushedAny = true;
                  if (typeof cur.cb === 'function') doneCbs.push(cur.cb);
                } else {
                  this._writeOffset += left;
                  left = 0;
                }
              }
              if (this._writeQueueHead >= q.length) {
                q.length = 0;
                this._writeQueueHead = 0;
              } else if (this._writeQueueHead >= 256 && this._writeQueueHead * 2 >= q.length) {
                q.splice(0, this._writeQueueHead);
                this._writeQueueHead = 0;
              }
              for (let ci = 0; ci < doneCbs.length; ci++) doneCbs[ci](null);
              if (this._writeOffset > 0) break;
              continue;
            }
          }
          const head = q[this._writeQueueHead];
          const rem = head.buf.byteLength - this._writeOffset;
          if (rem <= 0) {
            q[this._writeQueueHead++] = null;
            this._writeOffset = 0;
            if (this._writeQueueHead >= q.length) {
              q.length = 0;
              this._writeQueueHead = 0;
            }
            if (typeof head.cb === 'function') head.cb(null);
            continue;
          }
          const n = native.write(this._fd, head.buf, this._writeOffset, rem);
          if (n === null) break; // EAGAIN, wait for POLLOUT
          if (n < 0) {
            this._queueFailed(makeSysError(n, 'write'));
            return;
          }
          this._bytesWritten += n;
          this._writeOffset += n;
          this._writeQueueBytes = Math.max(0, (this._writeQueueBytes || 0) - n);
          if (this._timeoutMs > 0 || this._timeoutTimer !== null) this._resetTimeout();
          if (this._writeOffset >= head.buf.byteLength) {
            q[this._writeQueueHead++] = null;
            this._writeOffset = 0;
            flushedAny = true;
            if (this._writeQueueHead >= q.length) {
              q.length = 0;
              this._writeQueueHead = 0;
            } else if (this._writeQueueHead >= 256 && this._writeQueueHead * 2 >= q.length) {
              q.splice(0, this._writeQueueHead);
              this._writeQueueHead = 0;
            }
            if (typeof head.cb === 'function') head.cb(null);
          } else {
            break;
          }
        }
        if (this._writeQueueHead >= q.length && q.length > 0) {
          q.length = 0;
          this._writeQueueHead = 0;
        }
        if (flushedAny && q.length === 0) {
          const shouldDrain = this._needDrain;
          this._needDrain = false;
          if (shouldDrain) this.emit('drain');
        }
        if (this._wantEnd && q.length === 0 && !this._shutdownSent && !this.destroyed && this._fd >= 0) {
          this._shutdownSent = true;
          native.shutdownWrite(this._fd);
          this._writableFinished = true;
          this.emit('finish');
          if (this._readableEnded) {
            const closeFn = () => { if (!this._destroyed) this._closeNative(false); };
            if (typeof setImmediate === 'function') setImmediate(closeFn);
            else queueMicrotask(closeFn);
          }
        }
      } finally {
        this._flushingWrites = false;
      }
    }

    _closeNative(hadError) {
      if (this._destroyed) return;
      activeNetSockets.delete(this);
      const wasConnecting = this.connecting;
      this._destroyed = true;
      this.connecting = false;
      this.pending = true;
      if (Array.isArray(this._writeQueue) && this._writeQueue.length > 0) {
        const pendingWrites = this._writeQueue.slice(this._writeQueueHead || 0);
        this._writeQueue.length = 0;
        this._writeQueueHead = 0;
        this._writeOffset = 0;
        this._writeQueueBytes = 0;
        const writeErr = this._error || (wasConnecting
          ? makeNodeError('ERR_SOCKET_CLOSED_BEFORE_CONNECTION', 'Socket closed before the connection was established')
          : makeNodeError('ERR_STREAM_DESTROYED', 'Cannot call write after a stream was destroyed'));
        for (let i = 0; i < pendingWrites.length; i++) {
          const wcb = pendingWrites[i] && pendingWrites[i].cb;
          if (typeof wcb === 'function') queueMicrotask(() => wcb(writeErr));
        }
      }
      if (this._timeoutTimer !== null) {
        clearTimeout(this._timeoutTimer);
        this._timeoutTimer = null;
      }
      if (this._autoSelectState) {
        if (this._autoSelectState.timer !== null) {
          clearTimeout(this._autoSelectState.timer);
          this._autoSelectState.timer = null;
        }
        this._autoSelectState = null;
      }
      if (this._signal && this._onSignalAbort) {
        try { this._signal.removeEventListener('abort', this._onSignalAbort); } catch {}
        this._signal = null;
        this._onSignalAbort = null;
      }
      const fd = this._fd;
      this._fd = -1;
      this._handle = null;
      if (fd >= 0) {
        unregisterFd(fd);
        native.close(fd);
      }
      if (this._server) {
        this._server._onSocketClosed(this);
        this._server = null;
      }
      const had = Boolean(hadError || this._hadError);
      const sched = (globalThis.process && typeof globalThis.process.nextTick === 'function')
        ? globalThis.process.nextTick
        : queueMicrotask;
      sched(() => this.emit('close', had));
    }

    connect(...args) {
      let normalized;
      if (args.length > 0 && Array.isArray(args[0])) {
        if (args[0][normalizedArgsSymbol]) {
          normalized = args[0];
        } else {
          normalized = normalizeArgs(args[0]);
        }
      } else {
        normalized = normalizeArgs(args);
      }
      const opts = normalized[0] && typeof normalized[0] === 'object' ? normalized[0] : {};
      const cb = typeof normalized[1] === 'function' ? normalized[1] : undefined;

      if (opts.signal !== undefined && this._signal !== opts.signal) {
        this._attachAbortSignal(opts.signal);
      }

      if (opts.host !== undefined && typeof opts.host !== 'string') {
        throw makeNodeError('ERR_INVALID_ARG_TYPE', `The "options.host" property must be of type string.${fmtNetReceived(opts.host)}`, TypeError);
      }
      if (opts.path === undefined && opts.port === undefined) {
        throw makeNodeError('ERR_MISSING_ARGS', 'The "options" or "port" or "path" argument must be specified', TypeError);
      }

      const _cSnap = _alsSnap(); if (_cSnap) this._alsSnap = _cSnap;
      if (typeof cb === 'function') this.once('connect', _alsBind(cb));

      if (this._aborted) {
        this.connecting = true;
        return this;
      }

      if (this._destroyed) {
        this._destroyed = false;
        this._hadError = false;
        this._wantEnd = false;
        this._shutdownSent = false;
        this._writableEnded = false;
        this._writableFinished = false;
        this._readableEnded = false;
        this._writeQueue = [];
        this._hungUp = null;
        this._writeOffset = 0;
        this._writeQueueBytes = 0;
        this.bytesRead = 0;
        this._bytesWritten = 0;
        this.pending = true;
      }

      if (opts.path !== undefined) {
        if (typeof opts.path !== 'string') {
          throw makeNodeError('ERR_INVALID_ARG_TYPE', 'The "options.path" property must be of type string.', TypeError);
        }
        const res = parseJson(native.ipcConnect(opts.path));
        if (!res || res.errno !== undefined) {
          const err = makeSysError(res ? res.code : 'ENOENT', 'connect', { address: opts.path });
          queueMicrotask(() => { if (!this._destroyed) this.destroy(err); });
          return this;
        }
        this.connecting = Boolean(res.connecting);
        this._attachFd(res.fd, {});
        if (!this.connecting) {
          queueMicrotask(() => {
            if (!this.destroyed) {
              this.emit('connect');
              this.emit('ready');
              this._startReading();
              this._flushWrites();
            }
          });
        }
        return this;
      }

      if (opts.port !== undefined && typeof opts.port !== 'number' && typeof opts.port !== 'string') {
        throw makeNodeError('ERR_INVALID_ARG_TYPE', `The "options.port" property must be of type number or string.${fmtNetReceived(opts.port)}`, TypeError);
      }
      const port = validatePort(opts.port, 'port', true);
      if (opts.host !== undefined && opts.host !== null && typeof opts.host !== 'string') {
        throw makeNodeError('ERR_INVALID_ARG_TYPE', `The "options.host" property must be of type string.${fmtNetReceived(opts.host)}`, TypeError);
      }
      const host = opts.host || 'localhost';
      let rawFamily = opts.family;
      if (rawFamily === 'IPv4') rawFamily = 4;
      else if (rawFamily === 'IPv6') rawFamily = 6;
      if (rawFamily !== undefined && rawFamily !== 0 && rawFamily !== 4 && rawFamily !== 6) {
        throw makeNodeError('ERR_INVALID_ARG_VALUE', `The property 'options.family' must be one of: 0, 4, 6. Received ${opts.family}`, TypeError);
      }
      const family = rawFamily === 4 || rawFamily === 6 ? rawFamily : 0;
      if (opts.hints !== undefined) {
        if (typeof opts.hints !== 'number') {
          throw makeNodeError('ERR_INVALID_ARG_TYPE', `The "options.hints" property must be of type number.${fmtNetReceived(opts.hints)}`, TypeError);
        }
        const dnsMod = builtins.dns || {};
        const validMask = (dnsMod.ADDRCONFIG || 0) | (dnsMod.V4MAPPED || 0) | (dnsMod.ALL || 0);
        if (!Number.isInteger(opts.hints) || opts.hints < 0 || (typeof opts.lookup !== 'function' && opts.hints !== 0 && validMask !== 0 && (opts.hints & ~validMask) !== 0)) {
          throw makeNodeError('ERR_INVALID_ARG_VALUE', `The argument 'hints' is invalid. Received ${opts.hints}`, TypeError);
        }
      }
      if (opts.autoSelectFamily !== undefined && typeof opts.autoSelectFamily !== 'boolean') {
        throw makeNodeError('ERR_INVALID_ARG_TYPE', `The "options.autoSelectFamily" property must be of type boolean.${fmtNetReceived(opts.autoSelectFamily)}`, TypeError);
      }
      if (opts.autoSelectFamilyAttemptTimeout !== undefined) {
        if (typeof opts.autoSelectFamilyAttemptTimeout !== 'number') {
          throw makeNodeError('ERR_INVALID_ARG_TYPE', `The "options.autoSelectFamilyAttemptTimeout" property must be of type number.${fmtNetReceived(opts.autoSelectFamilyAttemptTimeout)}`, TypeError);
        }
        if (!Number.isInteger(opts.autoSelectFamilyAttemptTimeout) || opts.autoSelectFamilyAttemptTimeout < 1) {
          throw makeNodeError('ERR_OUT_OF_RANGE', `The value of "options.autoSelectFamilyAttemptTimeout" is out of range. Received ${opts.autoSelectFamilyAttemptTimeout}`, RangeError);
        }
      }
      const checkIsIP = (addr) => (builtins.net && typeof builtins.net.isIP === 'function' ? builtins.net.isIP(addr) : 0);
      if (opts.localAddress !== undefined && (typeof opts.localAddress !== 'string' || checkIsIP(opts.localAddress) === 0)) {
        throw makeNodeError('ERR_INVALID_IP_ADDRESS', `Invalid IP address: ${opts.localAddress}`, TypeError);
      }
      if (opts.localPort !== undefined && typeof opts.localPort !== 'number') {
        throw makeNodeError('ERR_INVALID_ARG_TYPE', `The "options.localPort" property must be of type number.${fmtNetReceived(opts.localPort)}`, TypeError);
      }
      const localAddr = opts.localAddress || '';
      const localPort = opts.localPort ? validatePort(opts.localPort, 'localPort', true) : 0;

      if (opts.lookup !== undefined && typeof opts.lookup !== 'function') {
        throw makeNodeError('ERR_INVALID_ARG_TYPE', 'The "options.lookup" property must be of type function.', TypeError);
      }
      const connBlockList = opts.blockList || this._blockList || null;

      const useAutoSelect = opts.autoSelectFamily !== undefined ? opts.autoSelectFamily : (family === 0 && defaultAutoSelectFamily);
      const attemptTimeoutMs = opts.autoSelectFamilyAttemptTimeout !== undefined
        ? (opts.autoSelectFamilyAttemptTimeout < 10 ? 10 : opts.autoSelectFamilyAttemptTimeout)
        : defaultAutoSelectFamilyAttemptTimeout;
      if (useAutoSelect) this.autoSelectFamilyAttemptedAddresses = [];
      else this.autoSelectFamilyAttemptedAddresses = undefined;

      const doTcpConnect = (targetHost, targetFamily, remainingTargets, errors) => {
        if (this._destroyed || this._aborted) return;
        const attemptLabel = `${targetHost}:${port}`;
        if (useAutoSelect && Array.isArray(this.autoSelectFamilyAttemptedAddresses)) {
          this.autoSelectFamilyAttemptedAddresses.push(attemptLabel);
        }
        this._remoteAddress = String(targetHost);
        this._remotePort = port;
        if (connBlockList && typeof connBlockList.check === 'function') {
          const ipVer = checkIsIP(String(targetHost));
          if (ipVer === 4 || ipVer === 6) {
            const famType = ipVer === 6 ? 'ipv6' : 'ipv4';
            if (connBlockList.check(String(targetHost), famType)) {
              const blkErr = makeNodeError('ERR_IP_BLOCKED', `IP address ${targetHost} is blocked by blockList`);
              blkErr.address = String(targetHost);
              if (remainingTargets && remainingTargets.length > 0) {
                errors.push(blkErr);
                const next = remainingTargets.shift();
                queueMicrotask(() => doTcpConnect(next.address, next.family || family, remainingTargets, errors));
                return;
              }
              if (errors && errors.length > 0) {
                errors.push(blkErr);
                const agg = typeof AggregateError === 'function' ? new AggregateError(errors, '') : blkErr;
                agg.code = blkErr.code;
                queueMicrotask(() => { if (!this._destroyed) this.destroy(agg); });
                return;
              }
              queueMicrotask(() => { if (!this._destroyed) this.destroy(blkErr); });
              return;
            }
          }
        }
        const res = parseJson(native.tcpConnect(String(targetHost), port, targetFamily, String(localAddr), localPort));
        if (!res || res.errno !== undefined) {
          const err = makeSysError(res ? res.code : 'ECONNREFUSED', 'connect', { address: String(targetHost), port });
          if (remainingTargets && remainingTargets.length > 0) {
            errors.push(err);
            const next = remainingTargets.shift();
            queueMicrotask(() => doTcpConnect(next.address, next.family || family, remainingTargets, errors));
            return;
          }
          if (errors && errors.length > 0) {
            errors.push(err);
            const agg = typeof AggregateError === 'function' ? new AggregateError(errors, '') : err;
            agg.code = err.code;
            queueMicrotask(() => { if (!this._destroyed) this.destroy(agg); });
            return;
          }
          queueMicrotask(() => { if (!this._destroyed) this.destroy(err); });
          return;
        }

        if (opts.noDelay) this._pendingConnectNoDelay = true;
        if (opts.keepAlive) {
          this._pendingConnectKeepAlive = true;
          this._pendingConnectKeepAliveDelay = opts.keepAliveInitialDelay;
        }
        if (host === 'localhost' && typeof opts.lookup !== 'function' && !this._localLookupAlreadyEmitted) {
          this._pendingLocalLookup = {
            address: (res.remoteAddress && res.remoteAddress !== 'localhost') ? res.remoteAddress : (family === 6 ? '::1' : '127.0.0.1'),
            family: res.remoteFamily === 'IPv6' ? 6 : (family === 6 ? 6 : 4),
            host: 'localhost',
          };
        }

        this._netPerfConnect = {
          startTime: globalThis.performance && typeof globalThis.performance.now === 'function' ? globalThis.performance.now() : 0,
          host: String(targetHost || host || 'localhost'),
          port: Number(port),
        };
        const alreadyConnected = !res.connecting;
        this.connecting = true;
        this._attachFd(res.fd, res);
        if (!alreadyConnected && remainingTargets && (remainingTargets.length > 0 || (errors && errors.length > 0))) {
          const state = {
            remaining: remainingTargets,
            errors: errors || [],
            doNext: (nextAddr, nextFam, rem, errs) => doTcpConnect(nextAddr, nextFam || family, rem, errs),
            timer: null,
          };
          this._autoSelectState = state;
          if (remainingTargets.length > 0) {
            state.timer = setTimeout(() => {
              state.timer = null;
              if (this._destroyed || !this.connecting || this._autoSelectState !== state) return;
              if (state.remaining.length === 0) return;
              const oldFd = this._fd;
              this._fd = -1;
              this._handle = null;
              if (oldFd >= 0) { unregisterFd(oldFd); native.close(oldFd); }
              state.errors.push(makeSysError('ETIMEDOUT', 'connect', { address: String(targetHost), port }));
              const next = state.remaining.shift();
              doTcpConnect(next.address, next.family || family, state.remaining, state.errors);
            }, attemptTimeoutMs);
            if (state.timer && typeof state.timer.unref === 'function') state.timer.unref();
          }
        }
        if (alreadyConnected) {
          this._autoSelectState = null;
          queueMicrotask(() => {
            if (!this._destroyed && this.connecting) {
              this.connecting = false;
              this.pending = Boolean(this.connecting);
              this._emitPendingLocalLookup();
              this._applyConnectSocketOpts();
              this._recordNetConnectPerf();
              this.emit('connect');
              this.emit('ready');
              this._startReading();
              this._flushWrites();
              scheduleBurst();
            }
          });
        }
      };

      const interleaveAutoSelectAddresses = (entries) => {
        if (entries.length <= 2) return entries.slice();
        const firstFam = entries[0].family || checkIsIP(entries[0].address);
        const primary = [];
        const secondary = [];
        for (let i = 0; i < entries.length; i++) {
          const fam = entries[i].family || checkIsIP(entries[i].address);
          if (fam === firstFam) primary.push(entries[i]);
          else secondary.push(entries[i]);
        }
        const out = [];
        const maxLen = Math.max(primary.length, secondary.length);
        for (let i = 0; i < maxLen; i++) {
          if (i < primary.length) out.push(primary[i]);
          if (i < secondary.length) out.push(secondary[i]);
        }
        return out;
      };
      const validateLookupEntry = (addr, fam) => {
        if (typeof addr !== 'string' || checkIsIP(addr) === 0) {
          return makeNodeError('ERR_INVALID_IP_ADDRESS', `Invalid IP address: ${addr}`, TypeError);
        }
        if (fam !== undefined && fam !== null && fam !== 0 && fam !== 4 && fam !== 6) {
          const famErr = makeNodeError('ERR_INVALID_ADDRESS_FAMILY', `Invalid address family: ${fam} ${host}:${port}`, RangeError);
          famErr.host = String(host);
          famErr.port = port;
          return famErr;
        }
        return null;
      };
      const isHostIpOrLocal = host === 'localhost' || checkIsIP(host) !== 0;
      const lookup = typeof opts.lookup === 'function' ? opts.lookup : isHostIpOrLocal ? undefined : builtins.dns?.lookup;
      if (lookup) {
        this.connecting = true;
        const lookupOpts = { family: lookup === opts.lookup ? rawFamily : family, hints: opts.hints || 0 };
        // Of every family, as the first may be one that the network does not have.
        if (useAutoSelect && family === 0) lookupOpts.all = true;
        lookup(String(host), lookupOpts, (err, address, resolvedFamily) => {
          if (this._destroyed || this._aborted) return;
          if (err) {
            this.connecting = false;
            this.emit('lookup', err, undefined, undefined, String(host));
            this.destroy(err);
            return;
          }
          if (Array.isArray(address) && address.length > 0) {
            for (let i = 0; i < address.length; i++) {
              const item = address[i] || {};
              const vErr = validateLookupEntry(item.address, item.family);
              if (vErr) {
                this.connecting = false;
                this.destroy(vErr);
                return;
              }
            }
            const list = useAutoSelect ? interleaveAutoSelectAddresses(address) : address.slice();
            const first = list.shift();
            this.emit('lookup', null, first.address, first.family || family, String(host));
            if (this._destroyed || this._aborted) return;
            doTcpConnect(first.address, first.family || family, list, []);
            return;
          }
          const addr = Array.isArray(address) ? (address[0] && address[0].address) : address;
          const fam = Array.isArray(address) ? (address[0] && address[0].family) : (resolvedFamily !== undefined ? resolvedFamily : family);
          const vErr = validateLookupEntry(addr, fam);
          if (vErr) {
            this.connecting = false;
            this.destroy(vErr);
            return;
          }
          this.emit('lookup', null, addr, fam, String(host));
          if (this._destroyed || this._aborted) return;
          doTcpConnect(addr, fam, null, null);
        });
        return this;
      }

      if (host === 'localhost' && opts.autoSelectFamily === true) {
        this.connecting = true;
        const resolvedFam = family === 6 ? 6 : 4;
        const resolvedAddr = resolvedFam === 6 ? '::1' : '127.0.0.1';
        queueMicrotask(() => {
          if (this._destroyed || this._aborted) return;
          this._localLookupAlreadyEmitted = true;
          this.emit('lookup', null, resolvedAddr, resolvedFam, 'localhost');
          if (this._destroyed || this._aborted) return;
          doTcpConnect('localhost', family, null, null);
        });
        return this;
      }

      doTcpConnect(host, family, null, null);
      return this;
    }

    on(event, listener) {
      super.on(event, listener);
      if (event === 'data' && this._readChunks.length > 0 && !this._paused) {
        queueMicrotask(() => this._drainReadChunksToData());
      } else if (event === 'readable' && this._readChunks.length > 0) {
        queueMicrotask(() => this.emit('readable'));
      }
      return this;
    }

    addListener(event, listener) {
      return this.on(event, listener);
    }

    _decodeNetChunk(buf) {
      if (!this._encoding) return buf;
      if (this._decoder) return this._decoder.write(buf);
      return buf.toString(this._encoding);
    }

    _drainReadChunksToData() {
      if (this._paused || this._readChunks.length === 0) return;
      // A listener may pause, or put something back.
      while (!this._paused && this._readChunks.length > 0) {
        const buf = this._readChunks.shift();
        this._readByteLen -= buf.byteLength;
        const payload = this._decodeNetChunk(buf);
        if (payload !== '') {
          const ahData = globalThis.__home_async_hooks_internal;
          if (ahData && this._alsFrame) ahData.runWithScope(0, 0, this, this._alsFrame, () => { this.emit('data', payload); }, this, []);
          else this.emit('data', payload);
        }
      }
      this._endAfterReading();
    }

    read(size) {
      if (this._readChunks.length === 0) return null;
      const combined = this._readChunks.length === 1 ? this._readChunks[0] : Buffer.concat(this._readChunks);
      if (typeof size === 'number' && size > 0 && size < combined.byteLength) {
        const out = combined.subarray(0, size);
        const rest = combined.subarray(size);
        this._readChunks = [rest];
        this._readByteLen = rest.byteLength;
        return this._decodeNetChunk(out);
      }
      this._readChunks = [];
      this._readByteLen = 0;
      if (this._endPending) this._endAfterReading();
      else if (this._paused && this._fd >= 0) scheduleBurst();
      return this._decodeNetChunk(combined);
    }

    unshift(chunk, encoding) {
      if (chunk === null || chunk === undefined) return;
      const bytes = toBytes(chunk, encoding);
      const buf = Buffer.from(bytes.buffer, bytes.byteOffset, bytes.byteLength);
      if (buf.byteLength === 0) return;
      this._readChunks.unshift(buf);
      this._readByteLen += buf.byteLength;
      if (!this._paused && this.listenerCount('data') > 0) {
        queueMicrotask(() => this._drainReadChunksToData());
      }
    }

    cork() {
      this._corked++;
    }

    _writev(chunks, cb) {
      if (!Array.isArray(chunks) || chunks.length === 0) {
        if (typeof cb === 'function') cb(null);
        return;
      }
      const bufs = [];
      let totalLen = 0;
      for (let i = 0; i < chunks.length; i++) {
        const entry = chunks[i];
        const b = toBytes(entry.chunk !== undefined ? entry.chunk : entry.buf, entry.encoding);
        bufs.push(b);
        totalLen += b.byteLength;
      }
      const combined = new Uint8Array(totalLen);
      let off = 0;
      for (let i = 0; i < bufs.length; i++) {
        combined.set(bufs[i], off);
        off += bufs[i].byteLength;
      }
      this._writeQueue.push({ buf: combined, cb });
      this._writeQueueBytes = (this._writeQueueBytes || 0) + combined.byteLength;
      if (!this.connecting && this._fd >= 0) {
        this._flushWrites();
        if (this._writeQueue.length > 0) scheduleBurst();
      }
    }

    _flushCorkedQueue() {
      if (this._writeQueue.length === 0) return;
      const queued = this._writeQueue.slice(this._writeQueueHead || 0);
      this._writeQueue.length = 0;
      this._writeQueueHead = 0;
      this._writeQueueBytes = 0;
      const chunks = queued.map((item) => ({ chunk: item.buf, encoding: 'buffer' }));
      const done = (err) => {
        for (let i = 0; i < queued.length; i++) {
          if (typeof queued[i].cb === 'function') queued[i].cb(err || null);
        }
      };
      this._writev(chunks, done);
    }

    uncork() {
      if (this._corked > 0) {
        this._corked--;
        if (this._corked === 0) {
          this._flushCorkedQueue();
          if (!this.connecting && this._fd >= 0) {
            this._flushWrites();
            if (this._writeQueue.length > 0) scheduleBurst();
          }
        }
      }
    }

    pipe(dest, opts) {
      if (!dest || typeof dest.write !== 'function') {
        throw makeNodeError('ERR_INVALID_ARG_TYPE', 'The "destination" argument must be a Writable stream.', TypeError);
      }
      const endOnFinish = !(opts && opts.end === false);
      const onData = (chunk) => {
        if (dest.write(chunk) === false) {
          this.pause();
        }
      };
      const onDrain = () => this.resume();
      const onEnd = () => {
        if (endOnFinish && typeof dest.end === 'function') dest.end();
      };
      // What has finished or closed takes no more.
      const onGone = () => this.unpipe(dest);
      const entry = { dest, onData, onDrain, onEnd, onGone };
      this._pipes.push(entry);
      this.on('data', onData);
      if (typeof dest.on === 'function') {
        dest.on('drain', onDrain);
        dest.on('finish', onGone);
        dest.on('close', onGone);
      }
      if (endOnFinish) this.once('end', onEnd);
      if (typeof dest.emit === 'function') dest.emit('pipe', this);
      this.resume();
      return dest;
    }

    unpipe(dest) {
      const detach = (entry) => {
        this.removeListener('data', entry.onData);
        this.removeListener('end', entry.onEnd);
        if (typeof entry.dest.removeListener === 'function') {
          entry.dest.removeListener('drain', entry.onDrain);
          entry.dest.removeListener('finish', entry.onGone);
          entry.dest.removeListener('close', entry.onGone);
        }
        if (typeof entry.dest.emit === 'function') entry.dest.emit('unpipe', this, { hasUnpiped: true });
      };
      const gone = dest === undefined ? this._pipes : this._pipes.filter((entry) => entry.dest === dest);
      if (dest !== undefined && gone.length === 0) return this;
      this._pipes = this._pipes.filter((entry) => !gone.includes(entry));
      if (this._pipes.length === 0) this.pause();
      for (const entry of gone) detach(entry);
      return this;
    }

    async *[Symbol.asyncIterator]() {
      const q = [];
      let done = false;
      let err = null;
      let wake = null;
      const notify = () => { if (wake) { const w = wake; wake = null; w(); } };
      const onData = (c) => { q.push(c); notify(); };
      const onEnd = () => { done = true; notify(); };
      const onClose = () => { done = true; notify(); };
      const onErr = (e) => { err = e; done = true; notify(); };
      this.on('data', onData);
      this.once('end', onEnd);
      this.once('close', onClose);
      this.once('error', onErr);
      try {
        while (true) {
          while (q.length > 0) yield q.shift();
          if (err) throw err;
          if (done) return;
          await new Promise((r) => { wake = r; });
        }
      } finally {
        this.removeListener('data', onData);
        this.removeListener('end', onEnd);
        this.removeListener('close', onClose);
        this.removeListener('error', onErr);
      }
    }

    [Symbol.asyncDispose]() {
      if (this._destroyed) return Promise.resolve();
      return new Promise((resolve) => {
        this.once('close', () => resolve());
        this.destroy();
      });
    }

    get _connecting() {
      return this.connecting;
    }

    emit(...args) {
      if (this._alsSnap) return this._alsSnap.call(this, super.emit, ...args);
      return super.emit(...args);
    }

    write(chunk, encoding, cb) {
      if (typeof encoding === 'function') encoding = _alsBind(encoding);
      else if (typeof cb === 'function') cb = _alsBind(cb);
      if (typeof encoding === 'function') { cb = encoding; encoding = undefined; }
      if (chunk === null) {
        throw makeNodeError('ERR_STREAM_NULL_VALUES', 'May not write null values to stream', TypeError);
      }
      if (typeof chunk !== 'string' && !ArrayBuffer.isView(chunk)) {
        throw makeNodeError('ERR_INVALID_ARG_TYPE', `The "chunk" argument must be of type string, Buffer, TypedArray, or DataView.${fmtNetReceived(chunk)}`, TypeError);
      }
      if (this._handleClosed) {
        this._handleClosed = false;
        const err = this._handle ? makeSysError('EBADF', 'write') : makeNodeError('ERR_SOCKET_CLOSED', 'Socket is closed');
        globalThis.process.nextTick(() => {
          if (typeof cb === 'function') cb(err);
          this.emit('error', err);
        });
        return false;
      }
      if (this.destroyed) {
        // Who asked hears of it. The socket has closed, and says nothing more.
        const err = this._readableEnded && this._writableEnded
          ? Object.assign(new Error('This socket has been ended by the other party'), { code: 'EPIPE' })
          : makeNodeError('ERR_STREAM_DESTROYED', 'Cannot call write after a stream was destroyed');
        if (typeof cb === 'function') (globalThis.process?.nextTick ?? queueMicrotask)(cb, err);
        return false;
      }
      if (this.writableEnded) {
        const err = this._readableEnded
          ? Object.assign(new Error('This socket has been ended by the other party'), { code: 'EPIPE' })
          : makeNodeError('ERR_STREAM_WRITE_AFTER_END', 'write after end');
        const nt = (globalThis.process && typeof globalThis.process.nextTick === 'function') ? globalThis.process.nextTick : queueMicrotask;
        nt(() => {
          if (typeof cb === 'function') cb(err);
          this.emit('error', err);
        });
        return false;
      }
      if (this._isStdioFd && this._fd >= 0) {
        const buf = toBytes(chunk, encoding);
        const fsMod = builtins.fs || builtins['node:fs'];
        if (fsMod && typeof fsMod.writeSync === 'function') {
          try {
            const written = fsMod.writeSync(this._fd, buf, 0, buf.byteLength);
            this._bytesWritten += typeof written === 'number' ? written : buf.byteLength;
            if (typeof cb === 'function') cb(null);
            return true;
          } catch (err) {
            if (typeof cb === 'function') cb(err);
            this.destroy(err);
            return false;
          }
        }
      }
      if (this._corked > 0) {
        const buf = toBytes(chunk, encoding);
        this._writeQueue.push({ buf, cb });
        this._writeQueueBytes = (this._writeQueueBytes || 0) + buf.byteLength;
        const ok = this.writableLength < this.writableHighWaterMark;
        if (!ok) this._needDrain = true;
        return ok;
      }
      // Ultra-fast path for UTF-8 strings: encode into native thread-local scratch
      // and send() in one C-API call with zero JS Buffer allocation!
      const syncBurstCap = 262144;
      const syncBytes = this._syncWrittenBytes || 0;
      if (typeof chunk === 'string' && (!encoding || encoding === 'utf8' || encoding === 'utf-8') &&
          this._writeQueue.length === 0 && !this.connecting && this._fd >= 0 &&
          syncBytes < syncBurstCap &&
          typeof native.writeString === 'function') {
        const schedCb = (fn, arg) => {
          const nt = (globalThis.process && typeof globalThis.process.nextTick === 'function') ? globalThis.process.nextTick : queueMicrotask;
          nt(() => fn(arg));
        };
        if (chunk.length === 0) {
          if (typeof cb === 'function') schedCb(cb, null);
          return true;
        }
        const res = native.writeString(this._fd, chunk);
        if (typeof res === 'number') {
          if (res >= 0) {
            this._bytesWritten += res;
            if (syncBytes === 0) queueMicrotask(() => { this._syncWrittenBytes = 0; });
            this._syncWrittenBytes = syncBytes + res;
            if (this._timeoutMs > 0 || this._timeoutTimer !== null) this._resetTimeout();
            if (!globalThis.__home_tool_net_host_integrated) scheduleBurst();
            if (typeof cb === 'function') schedCb(cb, null);
            return true;
          }
          const err = makeSysError(res, 'write');
          if (typeof cb === 'function') schedCb(cb, err);
          this._writeFailed(err);
          return false;
        }
        if (res !== null && res instanceof Uint8Array) {
          // Partial write: res holds only the unsent tail bytes.
          if (this._timeoutMs > 0 || this._timeoutTimer !== null) this._resetTimeout();
          this._writeQueue.push({ buf: res, cb });
          this._writeOffset = 0;
          this._writeQueueBytes = (this._writeQueueBytes || 0) + res.byteLength;
          this._needDrain = true;
          scheduleBurst();
          return false;
        }
        // null -> EAGAIN or > 64KB: fall through to Buffer path below.
      }
      const buf = toBytes(chunk, encoding);
      // Fast path: write directly when socket is connected and queue is empty
      // (avoids queue allocation, array shift, and redundant host poll sync).
      if (this._writeQueue.length === 0 && !this.connecting && this._fd >= 0 && syncBytes < syncBurstCap) {
        const schedCb = (fn, arg) => {
          const nt = (globalThis.process && typeof globalThis.process.nextTick === 'function') ? globalThis.process.nextTick : queueMicrotask;
          nt(() => fn(arg));
        };
        const len = buf.byteLength;
        if (len === 0) {
          if (typeof cb === 'function') schedCb(cb, null);
          return true;
        }
        const n = native.write(this._fd, buf, 0, len);
        if (n === len) {
          this._bytesWritten += n;
          if (syncBytes === 0) queueMicrotask(() => { this._syncWrittenBytes = 0; });
          this._syncWrittenBytes = syncBytes + n;
          if (this._timeoutMs > 0 || this._timeoutTimer !== null) this._resetTimeout();
          if (!globalThis.__home_tool_net_host_integrated) scheduleBurst();
          if (typeof cb === 'function') schedCb(cb, null);
          return true;
        }
        if (typeof n === 'number' && n < 0) {
          const err = makeSysError(n, 'write');
          if (typeof cb === 'function') schedCb(cb, err);
          this._writeFailed(err);
          return false;
        }
        if (typeof n === 'number' && n > 0) {
          this._bytesWritten += n;
          if (this._timeoutMs > 0 || this._timeoutTimer !== null) this._resetTimeout();
          this._writeQueue.push({ buf, cb });
          this._writeOffset = n;
          this._writeQueueBytes = (this._writeQueueBytes || 0) + (len - n);
          this._needDrain = true;
          scheduleBurst();
          return false;
        }
        // EAGAIN (n === null) -> fall through to queue
        this._writeQueue.push({ buf, cb });
        this._writeQueueBytes = (this._writeQueueBytes || 0) + len;
        this._needDrain = true;
        scheduleBurst();
        return false;
      }
      this._writeQueue.push({ buf, cb });
      this._writeQueueBytes = (this._writeQueueBytes || 0) + buf.byteLength;
      if (!this.connecting && this._fd >= 0 && syncBytes < syncBurstCap) {
        this._flushWrites();
        if (this._writeQueue.length > 0) scheduleBurst();
      } else if (!this.connecting && this._fd >= 0) {
        scheduleBurst();
      }
      if (this._writeQueue.length > 0) {
        this._needDrain = true;
        return false;
      }
      return true;
    }

    _emitPendingLocalLookup() {
      if (this._pendingLocalLookup) {
        const info = this._pendingLocalLookup;
        this._pendingLocalLookup = null;
        this.emit('lookup', null, info.address, info.family, info.host);
      }
    }

    _recordNetConnectPerf() {
      const p = this._netPerfConnect;
      if (!p) return;
      this._netPerfConnect = null;
      if (globalThis.performance && typeof globalThis.performance._recordEntry === 'function') {
        const now = typeof globalThis.performance.now === 'function' ? globalThis.performance.now() : p.startTime;
        globalThis.performance._recordEntry({
          name: 'connect',
          entryType: 'net',
          startTime: p.startTime,
          duration: Math.max(0, now - p.startTime),
          detail: { host: this.remoteAddress || p.host, port: this.remotePort || p.port },
        });
      }
    }

    _applyConnectSocketOpts() {
      if (this._pendingConnectNoDelay) {
        this._pendingConnectNoDelay = false;
        if (this._handle && typeof this._handle.setNoDelay === 'function') {
          this._handle.setNoDelay(true);
        } else if (this._fd >= 0) {
          native.setOpt(this._fd, 'noDelay', 1);
        }
      }
      if (this._pendingConnectKeepAlive) {
        this._pendingConnectKeepAlive = false;
        const delaySec = Math.max(0, Math.floor((Number(this._pendingConnectKeepAliveDelay) || 0) / 1000));
        if (this._handle && typeof this._handle.setKeepAlive === 'function') {
          this._handle.setKeepAlive(true, delaySec);
        } else if (this._fd >= 0) {
          native.setOpt(this._fd, 'keepAlive', 1);
        }
      }
    }

    end(chunk, encoding, cb) {
      if (typeof chunk === 'function') chunk = _alsBind(chunk);
      else if (typeof encoding === 'function') encoding = _alsBind(encoding);
      else if (typeof cb === 'function') cb = _alsBind(cb);
      if (typeof chunk === 'function') { cb = chunk; chunk = undefined; encoding = undefined; }
      else if (typeof encoding === 'function') { cb = encoding; encoding = undefined; }
      if (typeof cb === 'function') this.once('finish', cb);
      if (chunk !== undefined && chunk !== null) {
        this.write(chunk, encoding);
      }
      this._writableEnded = true;
      this._wantEnd = true;
      if (this._corked > 0) {
        this._corked = 0;
        this._flushCorkedQueue();
      }
      if (this._isStdioFd && this._fd >= 0) {
        if (!this._writableFinished) {
          this._writableFinished = true;
          queueMicrotask(() => {
            if (!this._destroyed) this.emit('finish');
            if (this._isAdoptedFileFd && !this._destroyed && (!this.allowHalfOpen || this._readableEnded)) {
              this.destroy();
            }
          });
        }
        return this;
      }
      if (!this.connecting && this._fd >= 0) {
        this._flushWrites();
        scheduleBurst();
      } else if (!this.connecting && this._fd < 0 && !this._writableFinished) {
        this._writableFinished = true;
        queueMicrotask(() => {
          if (!this._destroyed) this.emit('finish');
        });
      }
      return this;
    }

    destroy(err) {
      const sched = (globalThis.process && typeof globalThis.process.nextTick === 'function')
        ? globalThis.process.nextTick
        : queueMicrotask;
      if (this._destroyed) {
        if (err && !this._errorEmitted) {
          this._error = err;
          this._hadError = true;
          this._errorEmitted = true;
          sched(() => this.emit('error', err));
        }
        return this;
      }
      if (err) {
        this._error = err;
        this._hadError = true;
        this._errorEmitted = true;
        sched(() => this.emit('error', err));
      }
      this._closeNative(Boolean(err));
      return this;
    }

    destroySoon() {
      if (this.writable) this.end();
      if (this._writableFinished) this.destroy();
      else this.once('finish', () => this.destroy());
    }

    resetAndDestroy() {
      if (this._fd < 0 && !this.connecting) {
        return this.destroy(makeNodeError('ERR_SOCKET_CLOSED', 'Socket is closed'));
      }
      let lp = this.localPort;
      let rp = this.remotePort;
      if ((!lp || !rp) && this._fd >= 0) {
        const info = parseJson(native.sockAddr(this._fd));
        if (info) {
          if (!lp && info.localPort) lp = info.localPort;
          if (!rp && info.remotePort) rp = info.remotePort;
        }
      }
      if (lp > 0 && rp > 0) {
        let matched = false;
        for (const s of activeNetSockets) {
          if (s === this || s._destroyed) continue;
          let slp = s.localPort;
          let srp = s.remotePort;
          if ((!slp || !srp) && s._fd >= 0) {
            const sinfo = parseJson(native.sockAddr(s._fd));
            if (sinfo) {
              if (!slp && sinfo.localPort) slp = sinfo.localPort;
              if (!srp && sinfo.remotePort) srp = sinfo.remotePort;
            }
          }
          if (slp === rp && srp === lp) {
            matched = true;
            s._peerReset = true;
            setImmediate(() => {
              if (!s._destroyed) s.destroy(makeSysError('ECONNRESET', 'read'));
            });
          }
        }
        if (!matched) {
          pendingPeerResets.set(`${rp}:${lp}`, Date.now() + 2000);
        }
      }
      return this.destroy();
    }

    _read() {}

    pause() {
      this._paused = true;
      this._explicitResumed = false;
      if (this._handle) this._handle.reading = false;
      super.pause();
      hostFdsDirty = true;
      syncTimerRef();
      return this;
    }

    on(ev, fn) {
      if (ev === 'readable') this._explicitResumed = false;
      if (ev === 'data' && this._pauseOnConnectLocked) {
        this._inDataListenerAttach = true;
        try { return super.on(ev, fn); }
        finally { this._inDataListenerAttach = false; }
      }
      return super.on(ev, fn);
    }

    addListener(ev, fn) {
      return this.on(ev, fn);
    }

    resume() {
      if (this._inDataListenerAttach && this._pauseOnConnectLocked) return this;
      this._pauseOnConnectLocked = false;
      this._paused = false;
      this._explicitResumed = true;
      this._startedReading = true;
      if (this._handle) this._handle.reading = true;
      super.resume();
      syncTimerRef();
      if (this._readChunks.length > 0) {
        if (this.listenerCount('data') > 0) queueMicrotask(() => this._drainReadChunksToData());
        // With nobody to take it, what waits is dropped, so that the end behind it gets through.
        else (globalThis.process?.nextTick ?? queueMicrotask)(() => {
          if (this.listenerCount('readable') === 0) this._drainReadChunksToData();
        });
      }
      scheduleBurst();
      return this;
    }

    isPaused() {
      return this._paused;
    }

    setEncoding(enc) {
      if (enc !== undefined && enc !== null) {
        if (typeof enc !== 'string' || !Buffer.isEncoding(enc)) {
          throw makeNodeError('ERR_UNKNOWN_ENCODING', `Unknown encoding: ${enc}`, TypeError);
        }
      }
      this._encoding = enc || 'utf8';
      const SD = globalThis.__home_string_decoder;
      this._decoder = typeof SD === 'function' ? new SD(this._encoding) : null;
      return this;
    }

    get timeout() { return this._timeoutMs > 0 ? this._timeoutMs : undefined; }
    get timeout() {
      return this._timeoutMs > 0 ? this._timeoutMs : undefined;
    }
    set timeout(v) {
      this._timeoutMs = typeof v === 'number' && Number.isFinite(v) && v >= 0 ? v : 0;
    }

    setTimeout(msecs, cb) {
      if (typeof msecs !== 'number') {
        throw makeNodeError('ERR_INVALID_ARG_TYPE', `The "msecs" argument must be of type number.${fmtNetReceived(msecs)}`, TypeError);
      }
      if (!Number.isFinite(msecs) || msecs < 0) {
        throw makeNodeError('ERR_OUT_OF_RANGE', `The value of "msecs" is out of range. It must be a non-negative finite number. Received ${msecs}`, RangeError);
      }
      if (cb !== undefined && typeof cb !== 'function') {
        throw makeNodeError('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function.${fmtNetReceived(cb)}`, TypeError);
      }
      if (this._destroyed) return this;
      this._timeoutMs = msecs;
      if (typeof cb === 'function') this.once('timeout', cb);
      this._resetTimeout();
      return this;
    }

    setTypeOfService(value) {
      if (typeof value !== 'number' || Number.isNaN(value)) {
        throw makeNodeError('ERR_INVALID_ARG_TYPE', `The "value" argument must be of type number.${fmtNetReceived(value)}`, TypeError);
      }
      if (!Number.isInteger(value) || value < 0 || value > 255) {
        throw makeNodeError('ERR_OUT_OF_RANGE', `The value of "value" is out of range. It must be >= 0 and <= 255. Received ${value}`, RangeError);
      }
      this._tos = value & 0xff;
      return this;
    }

    getTypeOfService() {
      return typeof this._tos === 'number' ? this._tos : 0;
    }

    setNoDelay(noDelay = true) {
      const flag = Boolean(noDelay);
      if (this._noDelayApplied === flag) return this;
      this._noDelayApplied = flag;
      this._pendingNoDelay = flag;
      if (this._handle && typeof this._handle.setNoDelay === 'function') {
        this._handle.setNoDelay(flag);
      } else if (this._fd >= 0) {
        native.setOpt(this._fd, 'noDelay', flag ? 1 : 0);
      }
      return this;
    }

    setKeepAlive(enable = false, initialDelay = 0) {
      const flag = Boolean(enable);
      const delaySec = Math.trunc((Number(initialDelay) || 0) / 1000);
      if (this._keepAliveApplied === flag && (!flag || this._keepAliveDelaySec === delaySec)) {
        return this;
      }
      this._keepAliveApplied = flag;
      this._keepAliveDelaySec = delaySec;
      this._pendingKeepAlive = flag;
      if (this._handle && typeof this._handle.setKeepAlive === 'function') {
        this._handle.setKeepAlive(flag, delaySec);
      } else if (this._fd >= 0) {
        native.setOpt(this._fd, 'keepAlive', flag ? 1 : 0);
      }
      return this;
    }

    address() {
      if (this._fd < 0 || this.destroyed) return {};
      const info = parseJson(native.sockAddr(this._fd));
      if (!info || !info.localAddress) {
        return this.localAddress ? { address: this.localAddress, family: this.localFamily || 'IPv4', port: this.localPort || 0 } : {};
      }
      return { address: info.localAddress, family: info.localFamily, port: info.localPort };
    }

    ref() {
      if (this._refd) return this;
      this._refd = true;
      syncTimerRef();
      return this;
    }

    unref() {
      if (!this._refd) return this;
      this._refd = false;
      syncTimerRef();
      return this;
    }
  }

  class NetServer extends EventEmitter {
    constructor(options, connectionListener) {
      super();
      this._alsSnap = _alsSnap();
      this._initNetServer(options, connectionListener);
    }

    emit(...args) {
      if (this._alsSnap) return this._alsSnap.call(this, super.emit, ...args);
      return super.emit(...args);
    }

    _initNetServer(options, connectionListener) {
      let opts = {};
      let listener = connectionListener;
      if (typeof options === 'function') {
        listener = options;
      } else if (options !== undefined && options !== null && typeof options === 'object') {
        opts = options;
      } else if (options !== undefined) {
        throw makeNodeError('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${fmtNetReceived(options)}`, TypeError);
      }
      this._fd = -1;
      this._handle = null;
      this._refd = true;
      this._address = null;
      this._ipcPath = null;
      this._connections = new Set();
      this._closing = false;
      this._allowHalfOpen = Boolean(opts.allowHalfOpen);
      this.allowHalfOpen = this._allowHalfOpen;
      this._pauseOnConnect = Boolean(opts.pauseOnConnect);
      this._noDelay = Boolean(opts.noDelay);
      this._keepAlive = Boolean(opts.keepAlive);
      this.noDelay = this._noDelay;
      this.keepAlive = this._keepAlive;
      this.keepAliveInitialDelay = typeof opts.keepAliveInitialDelay === 'number' ? opts.keepAliveInitialDelay : 0;
      this._highWaterMark = typeof opts.highWaterMark === 'number' ? opts.highWaterMark : undefined;
      this._blockList = opts.blockList || null;
      this.listening = false;
      this.maxConnections = undefined;
      if (typeof listener === 'function') this.on('connection', listener);
    }

    [Symbol.for('nodejs.rejection')](err, event, ...args) {
      if (event === 'connection' && args[0] && typeof args[0].destroy === 'function') {
        args[0].destroy(err);
        return;
      }
      this.emit('error', err);
    }

    listen(...args) {
      const ahListen = globalThis.__home_async_hooks_internal;
      this._listenAlsFrame = ahListen ? ahListen.captureFrame() : null;
      if (this.listening) {
        throw makeNodeError('ERR_SERVER_ALREADY_LISTEN', 'Listen method has been called more than once without closing.');
      }
      let opts = {};
      let cb;
      if (args.length > 0 && typeof args[args.length - 1] === 'function') {
        cb = args.pop();
      }
      if (args.length === 0) {
        opts = { port: 0 };
      } else if (typeof args[0] === 'object' && args[0] !== null) {
        opts = args[0];
        const fmtListenOpts = () => { try { return JSON.stringify(opts); } catch { return String(opts); } };
        if (!('port' in opts) && !('path' in opts) && !('fd' in opts) && !('handle' in opts)) {
          throw makeNodeError('ERR_INVALID_ARG_VALUE', `The argument 'options' must have the property "port" or "path". Received ${fmtListenOpts()}`, TypeError);
        }
        if ('fd' in opts && !('port' in opts) && !('path' in opts) && (typeof opts.fd !== 'number' || !Number.isInteger(opts.fd) || opts.fd < 0)) {
          throw makeNodeError('ERR_INVALID_ARG_VALUE', `The argument 'options' must have the property "port" or "path". Received ${fmtListenOpts()}`, TypeError);
        }
        if ('path' in opts && opts.path !== undefined && typeof opts.path !== 'string') {
          throw makeNodeError('ERR_INVALID_ARG_VALUE', `The argument 'options' is invalid. Received ${opts}`, TypeError);
        }
        if ('port' in opts && opts.port !== undefined && opts.port !== null && typeof opts.port !== 'number' && typeof opts.port !== 'string') {
          throw makeNodeError('ERR_INVALID_ARG_VALUE', `The argument 'options' is invalid. Received ${opts}`, TypeError);
        }
      } else if (typeof args[0] === 'boolean' || typeof args[0] === 'symbol') {
        throw makeNodeError('ERR_INVALID_ARG_VALUE', `The argument 'options' is invalid. Received ${String(args[0])}`, TypeError);
      } else if (typeof args[0] === 'string' && args[0].trim() !== '' && isNaN(Number(args[0]))) {
        opts = { path: args[0], backlog: typeof args[1] === 'number' ? args[1] : undefined };
      } else {
        opts = { port: args[0] };
        if (typeof args[1] === 'string') {
          opts.host = args[1];
          if (typeof args[2] === 'number') opts.backlog = args[2];
        } else if (typeof args[1] === 'number') {
          opts.backlog = args[1];
        }
      }

      if (opts.signal !== undefined) {
        if (opts.signal === null || typeof opts.signal !== 'object' || typeof opts.signal.aborted !== 'boolean' || typeof opts.signal.addEventListener !== 'function') {
          throw makeNodeError('ERR_INVALID_ARG_TYPE', 'The "options.signal" property must be an instance of AbortSignal.', TypeError);
        }
        if (opts.signal.aborted) {
          queueMicrotask(() => this.emit('close'));
          return this;
        }
      }

      if (typeof cb === 'function') this.once('listening', cb);
      const backlog = typeof opts.backlog === 'number' ? opts.backlog : 511;

      const hasPort = 'port' in opts && (opts.port !== undefined || !opts.path);
      if ('fd' in opts && !('port' in opts) && !('path' in opts)) {
        const fd = opts.fd;
        const addrInfo = fd <= 2 ? null : parseJson(native.sockAddr(fd));
        if (fd <= 2 || !addrInfo || (!addrInfo.localFamily && !addrInfo.localAddress && !addrInfo.localPort) || addrInfo.remotePort > 0 || addrInfo.remoteAddress) {
          const err = makeSysError('EINVAL', 'listen');
          queueMicrotask(() => this.emit('error', err));
          return this;
        }
        this._fd = fd;
        this._address = {
          address: addrInfo.localAddress || (addrInfo.localFamily === 'IPv6' ? '::' : '0.0.0.0'),
          family: addrInfo.localFamily || 'IPv4',
          port: addrInfo.localPort || 0,
        };
        this._connectionKey = `${this._address.family === 'IPv6' ? '6' : '4'}:${this._address.address}:${this._address.port}`;
      } else if (opts.path && !('port' in opts)) {
        const res = parseJson(native.ipcListen(String(opts.path), backlog));
        if (!res || res.errno !== undefined) {
          const err = makeSysError(res ? res.code : 'EADDRINUSE', 'listen', { address: String(opts.path) });
          queueMicrotask(() => this.emit('error', err));
          return this;
        }
        this._fd = res.fd;
        this._ipcPath = String(opts.path);
        this._address = this._ipcPath;
        if ((opts.readableAll || opts.writableAll) && builtins.fs && typeof builtins.fs.chmodSync === 'function') {
          try {
            const curMode = typeof builtins.fs.statSync === 'function' ? (builtins.fs.statSync(this._ipcPath).mode & 0o777) : 0o600;
            let nextMode = curMode;
            if (opts.readableAll) nextMode |= 0o444;
            if (opts.writableAll) nextMode |= 0o222;
            builtins.fs.chmodSync(this._ipcPath, nextMode);
          } catch {}
        }
      } else {
        this._clusterExclusive = Boolean(opts.exclusive || opts.reusePort);
        const reusePort = Boolean(opts.reusePort);
        const port = hasPort && opts.port !== undefined && opts.port !== null ? validatePort(opts.port, 'port', true) : 0;
        const host = opts.host !== undefined && opts.host !== null ? String(opts.host) : '';
        let res;
        if (!host) {
          res = parseJson(native.tcpListen('::', port, opts.ipv6Only ? 6 : 0, backlog, true, reusePort));
          if (!res || res.errno !== undefined) {
            res = parseJson(native.tcpListen('0.0.0.0', port, 4, backlog, true, reusePort));
          }
        } else {
          const family = host.includes(':') ? (opts.ipv6Only ? 6 : 0) : 4;
          res = parseJson(native.tcpListen(host, port, family, backlog, true, reusePort));
        }
        if (!res || res.errno !== undefined) {
          const errCode = res ? res.code : 'EADDRINUSE';
          const clusterMod = builtins.cluster || builtins['node:cluster'];
          if (errCode === 'EADDRINUSE' && !this._clusterExclusive && port > 0 && clusterMod && clusterMod.isWorker && typeof clusterMod._requestSharedListen === 'function') {
            const selfSrv = this;
            clusterMod._requestSharedListen({ port, host: host || '0.0.0.0' }, (sharedAddr) => {
              if (sharedAddr) {
                selfSrv._fd = -1;
                selfSrv._address = {
                  address: sharedAddr.address || host || '0.0.0.0',
                  family: sharedAddr.family || (sharedAddr.addressType === 6 ? 'IPv6' : 'IPv4'),
                  port: typeof sharedAddr.port === 'number' ? sharedAddr.port : port,
                };
                selfSrv._connectionKey = `${selfSrv._address.family === 'IPv6' ? '6' : '4'}:${selfSrv._address.address}:${selfSrv._address.port}`;
                selfSrv.listening = true;
                selfSrv._closing = false;
                selfSrv._handle = {
                  fd: -1,
                  close(cb2) { selfSrv.close(cb2); },
                  getsockname(out) {
                    if (out && typeof out === 'object') Object.assign(out, selfSrv._address);
                    return 0;
                  },
                  ref() { selfSrv.ref(); },
                  unref() { selfSrv.unref(); },
                };
                selfSrv.emit('listening');
                if (typeof clusterMod._notifyListening === 'function') {
                  clusterMod._notifyListening(selfSrv);
                }
              } else {
                const err = makeSysError('EADDRINUSE', 'listen', { address: host || '0.0.0.0', port });
                selfSrv.emit('error', err);
              }
            });
            return this;
          }
          const err = makeSysError(errCode, 'listen', { address: host || '0.0.0.0', port });
          queueMicrotask(() => this.emit('error', err));
          return this;
        }
        this._fd = res.fd;
        this._address = { address: res.address, family: res.family, port: res.port };
        this._connectionKey = `${res.family === 'IPv6' ? '6' : '4'}:${res.address || (res.family === 'IPv6' ? '::' : '0.0.0.0')}:${port}`;
      }

      this.listening = true;
      this._closing = false;
      const self = this;
      this._handle = {
        fd: this._fd,
        onconnection(err, clientHandle) {
          if (err || !clientHandle) return;
          const sock = clientHandle._socket;
          if (!sock) return;
          if (self.noDelay) {
            sock._noDelayApplied = true;
            sock._pendingNoDelay = true;
            if (typeof clientHandle.setNoDelay === 'function') clientHandle.setNoDelay(true);
          }
          if (self.keepAlive) {
            sock._keepAliveApplied = true;
            sock._keepAliveDelaySec = Math.trunc((Number(self.keepAliveInitialDelay) || 0) / 1000);
            sock._pendingKeepAlive = true;
            if (typeof clientHandle.setKeepAlive === 'function') {
              clientHandle.setKeepAlive(true, self.keepAliveInitialDelay);
            }
          }
          self._connections.add(sock);
          sock._alsFrame = self._listenAlsFrame || null;
          const ahConn = globalThis.__home_async_hooks_internal;
          if (ahConn && sock._alsFrame) {
            ahConn.runWithScope(0, 0, self, sock._alsFrame, () => { self.emit('connection', sock); }, self, []);
          } else {
            self.emit('connection', sock);
          }
        },
        close(cb2) { self.close(cb2); },
        getsockname(out) {
          if (out && typeof out === 'object' && self._address && typeof self._address === 'object') {
            out.address = self._address.address;
            out.family = self._address.family;
            out.port = self._address.port;
          }
          return 0;
        },
        ref() { self.ref(); },
        unref() { self.unref(); },
      };
      registerFd({
        fd: this._fd,
        kind: 'tcp-server',
        get refd() { return self._refd; },
        wantOut: () => false,
        onPoll: () => self._acceptPending(),
      });

      if (opts.signal && typeof opts.signal.addEventListener === 'function') {
        const onAbort = () => { if (this.listening) this.close(); };
        this._signal = opts.signal;
        this._onSignalAbort = onAbort;
        opts.signal.addEventListener('abort', onAbort, { once: true });
      }

      const emitListening = () => {
        if (this.listening) {
          this.emit('listening');
          const clusterMod = builtins.cluster || builtins['node:cluster'];
          if (clusterMod && clusterMod.isWorker && typeof clusterMod._notifyListening === 'function') {
            clusterMod._notifyListening(this);
          }
        }
      };
      if (typeof setImmediate === 'function') setImmediate(emitListening);
      else queueMicrotask(emitListening);
      return this;
    }

    _acceptPending() {
      if (!this.listening || this._fd < 0) return;
      for (let i = 0; i < 32; i++) {
        if (!this.listening || this._fd < 0) break;
        const raw = native.tcpAccept(this._fd);
        if (raw === null) break;
        const info = parseJson(raw);
        if (!info || info.errno !== undefined) break;
        if (typeof this.maxConnections === 'number' && this._connections.size >= this.maxConnections) {
          native.close(info.fd);
          this.emit('drop', {
            localAddress: info.localAddress,
            localPort: info.localPort,
            localFamily: info.localFamily,
            remoteAddress: info.remoteAddress,
            remotePort: info.remotePort,
            remoteFamily: info.remoteFamily,
          });
          continue;
        }
        if (this._blockList && typeof this._blockList.check === 'function' && info.remoteAddress) {
          const fam = (info.remoteFamily === 'IPv6' || String(info.remoteAddress).includes(':')) ? 'ipv6' : 'ipv4';
          if (this._blockList.check(info.remoteAddress, fam)) {
            native.close(info.fd);
            this.emit('drop', {
              localAddress: info.localAddress,
              localPort: info.localPort,
              localFamily: info.localFamily,
              remoteAddress: info.remoteAddress,
              remotePort: info.remotePort,
              remoteFamily: info.remoteFamily,
            });
            continue;
          }
        }
        const sock = new NetSocket({
          allowHalfOpen: this._allowHalfOpen,
          ...(this._highWaterMark !== undefined ? { highWaterMark: this._highWaterMark } : {}),
        });
        sock._server = this;
        sock.server = this;
        if (this._pauseOnConnect) {
          sock._paused = true;
          sock._pauseOnConnectLocked = true;
        }
        sock._attachFd(info.fd, info);
        if (this._handle && typeof this._handle.onconnection === 'function') {
          this._handle.onconnection(null, sock._handle);
        } else {
          if (this._noDelay) native.setOpt(info.fd, 'noDelay', 1);
          if (this._keepAlive) native.setOpt(info.fd, 'keepAlive', 1);
          this._connections.add(sock);
          this.emit('connection', sock);
        }
      }
    }

    _onSocketClosed(sock) {
      this._connections.delete(sock);
      if (this._closing && this._connections.size === 0) {
        this._closing = false;
        queueMicrotask(() => this.emit('close'));
      }
    }

    address() {
      if (!this.listening) return null;
      if (this._handle && typeof this._handle.getsockname === 'function') {
        const out = {};
        const err = this._handle.getsockname(out);
        if (typeof err === 'number' && err < 0) {
          const name = ERRNO_NAMES[-err] || String(-err);
          const e = new Error(`address ${name}`);
          e.code = name;
          e.errno = err;
          e.syscall = 'address';
          throw e;
        }
      }
      return this._address;
    }

    getConnections(cb) {
      if (typeof cb === 'function') {
        queueMicrotask(() => cb(null, this._connections.size));
      }
      return this;
    }

    close(cb) {
      if (typeof cb === 'function') {
        if (!this.listening && !this._closing) {
          queueMicrotask(() => cb(makeNodeError('ERR_SERVER_NOT_RUNNING', 'Server is not running.')));
          return this;
        }
        this.once('close', () => cb());
      }
      if (!this.listening) return this;
      this.listening = false;
      const clusterMod = builtins.cluster || builtins['node:cluster'];
      if (clusterMod && clusterMod.isWorker && globalThis.process && globalThis.process.connected && typeof globalThis.process.send === 'function') {
        try { globalThis.process.send({ cmd: 'HOME_CLUSTER', act: 'close' }); } catch {}
      }
      const fd = this._fd;
      this._fd = -1;
      this._handle = null;
      if (fd >= 0) {
        unregisterFd(fd);
        native.close(fd);
      }
      if (this._ipcPath) {
        try { builtins.fs.unlinkSync(this._ipcPath); } catch {}
        this._ipcPath = null;
      }
      if (this._signal && this._onSignalAbort) {
        this._signal.removeEventListener('abort', this._onSignalAbort);
        this._signal = null;
        this._onSignalAbort = null;
      }
      if (this._connections.size === 0) {
        queueMicrotask(() => this.emit('close'));
      } else {
        this._closing = true;
      }
      return this;
    }

    [Symbol.asyncDispose]() {
      if (!this.listening && !this._closing) return Promise.resolve();
      return new Promise((resolve) => this.close(() => resolve()));
    }

    ref() {
      if (this._refd) return this;
      this._refd = true;
      syncTimerRef();
      return this;
    }

    unref() {
      if (!this._refd) return this;
      this._refd = false;
      syncTimerRef();
      return this;
    }
  }

  function CallableNetServer(options, connectionListener) {
    if (!new.target && this && this instanceof NetServer) {
      EventEmitter.call(this);
      this._initNetServer(options, connectionListener);
      return this;
    }
    return Reflect.construct(NetServer, [options, connectionListener], new.target || CallableNetServer);
  }
  CallableNetServer.prototype = NetServer.prototype;
  Object.setPrototypeOf(CallableNetServer, NetServer);

  function CallableNetSocket(options) {
    return Reflect.construct(NetSocket, [options], new.target || CallableNetSocket);
  }
  CallableNetSocket.prototype = NetSocket.prototype;
  Object.setPrototypeOf(CallableNetSocket, NetSocket);

  function createServer(options, connectionListener) {
    return new NetServer(options, connectionListener);
  }

  function connect(...args) {
    let normalized;
    if (args.length > 0 && Array.isArray(args[0])) {
      normalized = args[0][normalizedArgsSymbol] ? args[0] : normalizeArgs(args[0]);
    } else {
      normalized = normalizeArgs(args);
    }
    const options = normalized[0];
    const sock = new NetSocket(options);
    return sock.connect(normalized);
  }

  const netApi = builtins.net || {};
  netApi.Server = CallableNetServer;
  netApi.Socket = CallableNetSocket;
  netApi.Stream = CallableNetSocket;
  netApi.createServer = createServer;
  netApi.createConnection = connect;
  netApi.connect = connect;
  netApi._normalizeArgs = normalizeArgs;
  let warnedSimultaneousAccepts = false;
  netApi._setSimultaneousAccepts = function _setSimultaneousAccepts() {
    if (!warnedSimultaneousAccepts) {
      warnedSimultaneousAccepts = true;
      if (globalThis.process && typeof globalThis.process.emitWarning === 'function') {
        globalThis.process.emitWarning(
          'net._setSimultaneousAccepts() is deprecated and will be removed.',
          'DeprecationWarning',
          'DEP0121',
        );
      }
    }
  };
  netApi.getDefaultAutoSelectFamily = () => defaultAutoSelectFamily;
  netApi.setDefaultAutoSelectFamily = (v) => {
    if (typeof v !== 'boolean') throw makeNodeError('ERR_INVALID_ARG_TYPE', 'The "value" argument must be of type boolean.', TypeError);
    defaultAutoSelectFamily = v;
    sharedAutoSelect.family = v;
  };
  netApi.getDefaultAutoSelectFamilyAttemptTimeout = () => defaultAutoSelectFamilyAttemptTimeout;
  netApi.setDefaultAutoSelectFamilyAttemptTimeout = (v) => {
    if (typeof v !== 'number' || v < 1) throw makeNodeError('ERR_OUT_OF_RANGE', 'The value of "value" is out of range.', RangeError);
    defaultAutoSelectFamilyAttemptTimeout = v < 10 ? 10 : v;
    sharedAutoSelect.timeout = defaultAutoSelectFamilyAttemptTimeout;
  };
  builtins.net = netApi;
  builtins['node:net'] = netApi;

  // ---- node:dgram ----
  const kDgramStateSymbol = Symbol('state symbol');
  class DgramSocket extends EventEmitter {
    constructor(typeOrOpts, listener) {
      super();
      this._alsSnap = _alsSnap();
      if (typeof listener === 'function') listener = _alsBind(listener);
      let opts = {};
      if (typeof typeOrOpts === 'string') {
        opts = { type: typeOrOpts };
      } else if (typeOrOpts && typeof typeOrOpts === 'object') {
        opts = typeOrOpts;
      } else {
        throw makeNodeError('ERR_SOCKET_BAD_TYPE', 'Bad socket type specified. Valid types are: udp4, udp6', TypeError);
      }
      if (opts.type !== 'udp4' && opts.type !== 'udp6') {
        throw makeNodeError('ERR_SOCKET_BAD_TYPE', 'Bad socket type specified. Valid types are: udp4, udp6', TypeError);
      }
      this._type = opts.type;
      this._family = opts.type === 'udp6' ? 6 : 4;
      this._dgramReuseAddr = Boolean(opts.reuseAddr);
      this._dgramReusePort = Boolean(opts.reusePort);
      this._dgramReceiving = false;
      this._dgramBindState = 0;
      this._dgramQueue = undefined;
      if (opts.lookup !== undefined && typeof opts.lookup !== 'function') {
        throw makeNodeError('ERR_INVALID_ARG_TYPE', `The "lookup" argument must be of type function.${fmtNetReceived(opts.lookup)}`, TypeError);
      }
      this._lookup = opts.lookup || null;
      this._fd = native.udpCreate(this._family);
      this._refd = true;
      this._bound = false;
      this._connecting = false;
      this._connected = false;
      this._closed = false;
      this._address = null;
      this._remoteAddress = null;
      this._recvBufSize = opts.recvBufferSize || 65536;
      this._sendBufSize = opts.sendBufferSize || 65536;
      const self = this;
      const defaultLookup = function lookup(address, callback) {
        const lookupFn = self._lookup || (builtins.dns && typeof builtins.dns.lookup === 'function' ? builtins.dns.lookup : null);
        if (lookupFn) {
          lookupFn(address, self._family, (err, ip) => callback(err, ip || address));
        } else {
          queueMicrotask(() => callback(null, address));
        }
      };
      const defaultSocketSend = function send(buf, off, len, port, addr) {
        return native.udpSendTo(self._fd, buf, off, len, addr, port, self._family);
      };
      const dgramHandle = {
        get fd() { return self._closed ? -1 : self._fd; },
        lookup: defaultLookup,
        _defaultLookup: defaultLookup,
        socket: {
          send: defaultSocketSend,
          _defaultSend: defaultSocketSend,
        },
        bind(ip, port) {
          return parseJson(native.udpBind(self._fd, ip, port, self._family, self._dgramReuseAddr, self._dgramReusePort));
        },
        onmessage(nread, _handle, buf, rinfo) {
          if (nread < 0) {
            const err = makeSysError('EIO', 'recvmsg');
            err.message = `recvmsg ${err.code || 'EIO'}`;
            self.emit('error', err);
            return;
          }
          if (buf) self.emit('message', buf, rinfo || {});
        },
      };
      this[kDgramStateSymbol] = { handle: dgramHandle, type: this._type };
      if (this._fd >= 0) {
        if (opts.recvBufferSize) native.setOpt(this._fd, 'recvBufSize', opts.recvBufferSize);
        if (opts.sendBufferSize) native.setOpt(this._fd, 'sendBufSize', opts.sendBufferSize);
      }
      if (opts.signal !== undefined) {
        if (opts.signal === null || typeof opts.signal !== 'object' || typeof opts.signal.aborted !== 'boolean' || typeof opts.signal.addEventListener !== 'function') {
          throw makeNodeError('ERR_INVALID_ARG_TYPE', 'The "options.signal" property must be an instance of AbortSignal.', TypeError);
        }
      }
      if (typeof listener === 'function') this.on('message', listener);
      if (opts.signal) {
        const onAbort = () => {
          if (!this._closed && this._fd >= 0) this.close();
        };
        this._signal = opts.signal;
        this._onSignalAbort = onAbort;
        if (opts.signal.aborted) queueMicrotask(onAbort);
        else opts.signal.addEventListener('abort', onAbort, { once: true });
      }
      if (builtins.diagnostics_channel && typeof builtins.diagnostics_channel.channel === 'function') {
        const udpCh = builtins.diagnostics_channel.channel('udp.socket');
        if (udpCh && udpCh.hasSubscribers) udpCh.publish({ socket: this });
      }
    }

    _ensureRegistered() {
      if (this._fd < 0 || this._closed || registry.has(this._fd)) return;
      const self = this;
      registerFd({
        fd: this._fd,
        kind: 'udp',
        get refd() { return self._refd; },
        wantOut: () => false,
        onPoll: () => self._drainRecv(),
      });
    }

    _drainRecv() {
      if (this._fd < 0 || this._closed) return;
      for (let i = 0; i < 32; i++) {
        if (this._fd < 0 || this._closed) break;
        const res = native.udpRecvFrom(this._fd, 65536);
        if (res === null) break;
        if (typeof res === 'number') {
          this.emit('error', makeSysError(res, 'recvfrom'));
          break;
        }
        const [u8, address, port, family] = res;
        const buf = Buffer.from(u8.buffer, u8.byteOffset, u8.byteLength);
        this.emit('message', buf, { address, family, port, size: buf.byteLength });
      }
    }

    bind(port, address, cb) {
      if (this._closed || this._fd < 0) {
        throw makeNodeError('ERR_SOCKET_DGRAM_NOT_RUNNING', 'Not running');
      }
      if (this._bound) {
        throw makeNodeError('ERR_SOCKET_ALREADY_BOUND', 'Socket is already bound');
      }
      let opts = {};
      if (typeof port === 'function') { cb = port; port = 0; address = undefined; }
      else if (typeof port === 'object' && port !== null) {
        opts = port;
        if (typeof address === 'function') cb = address;
        port = opts.port || 0;
        address = opts.address;
      } else if (typeof address === 'function') {
        cb = address;
        address = undefined;
      }
      if (typeof cb === 'function') this.once('listening', cb);
      const p = port ? validatePort(port, 'port', true) : 0;
      const host = address ? String(address) : (this._family === 6 ? '::' : '0.0.0.0');
      const handle = this[kDgramStateSymbol] && this[kDgramStateSymbol].handle;
      const doBind = (resolvedHost) => {
        if (this._closed || this._fd < 0) return;
        const finishBind = (clusterHandle) => {
          if (this._closed || this._fd < 0) {
            if (clusterHandle && typeof clusterHandle.close === 'function') clusterHandle.close();
            return;
          }
          const res = handle && typeof handle.bind === 'function'
            ? handle.bind(resolvedHost, p)
            : parseJson(native.udpBind(this._fd, resolvedHost, p, this._family, this._dgramReuseAddr, this._dgramReusePort));
          if (!res || res.errno !== undefined) {
            if (clusterHandle && typeof clusterHandle.close === 'function') clusterHandle.close();
            const err = makeSysError(res ? res.code : 'EADDRINUSE', 'bind', { address: resolvedHost, port: p });
            if (typeof cb === 'function') this.removeListener('listening', cb);
            queueMicrotask(() => this.emit('error', err));
            return;
          }
          this._bound = true;
          this._address = { address: res.address, family: res.family, port: res.port };
          this._ensureRegistered();
          queueMicrotask(() => {
            if (!this._closed) this.emit('listening');
          });
        };
        const clusterMod = builtins.cluster || builtins['node:cluster'];
        if (clusterMod && clusterMod.isWorker && typeof clusterMod._getServer === 'function' && !opts.exclusive && !this._dgramReusePort) {
          clusterMod._getServer(this, {
            address: resolvedHost,
            port: p,
            addressType: this._family === 6 ? 'udp6' : 'udp4',
            fd: -1,
            flags: this._dgramReuseAddr ? 1 : 0,
          }, (err, clusterHandle) => {
            if (this._closed || this._fd < 0) {
              if (clusterHandle && typeof clusterHandle.close === 'function') clusterHandle.close();
              return;
            }
            if (err) {
              const bindErr = typeof err === 'object' ? err : makeSysError('EADDRINUSE', 'bind', { address: resolvedHost, port: p });
              if (typeof cb === 'function') this.removeListener('listening', cb);
              queueMicrotask(() => this.emit('error', bindErr));
              return;
            }
            finishBind(clusterHandle);
          });
          return;
        }
        finishBind(null);
      };
      if (handle && typeof handle.lookup === 'function') {
        handle.lookup(host, (err, ip) => {
          if (this._closed || this._fd < 0) return;
          if (err) {
            if (typeof cb === 'function') this.removeListener('listening', cb);
            this.emit('error', err);
            return;
          }
          doBind(ip || host);
        });
      } else {
        doBind(host);
      }
      return this;
    }

    connect(port, address, cb) {
      if (typeof address === 'function') { cb = address; address = undefined; }
      if (this._closed || this._fd < 0) throw makeNodeError('ERR_SOCKET_DGRAM_NOT_RUNNING', 'Not running');
      const p = validatePort(port, 'Port', false);
      if (this._connecting || this._connected) throw makeNodeError('ERR_SOCKET_DGRAM_IS_CONNECTED', 'Already connected');
      const host = address ? String(address) : (this._family === 6 ? '::1' : '127.0.0.1');
      if (!this._bound) {
        const bres = parseJson(native.udpBind(this._fd, this._family === 6 ? '::' : '0.0.0.0', 0, this._family, this._dgramReuseAddr, this._dgramReusePort));
        if (bres && !bres.errno) {
          this._bound = true;
          this._address = { address: bres.address, family: bres.family, port: bres.port };
        }
      }
      const rc = native.udpConnect(this._fd, host, p, this._family);
      if (rc < 0) {
        const err = makeSysError(rc, 'connect', { address: host, port: p });
        if (typeof cb === 'function') queueMicrotask(() => cb(err));
        else queueMicrotask(() => this.emit('error', err));
        return;
      }
      this._connecting = true;
      this._remoteAddress = { address: host === 'localhost' ? (this._family === 6 ? '::1' : '127.0.0.1') : host, family: this._family === 6 ? 'IPv6' : 'IPv4', port: p };
      this._ensureRegistered();
      queueMicrotask(() => {
        if (this._closed) return;
        this._connecting = false;
        this._connected = true;
        if (typeof cb === 'function') cb(null);
        this.emit('connect');
      });
    }

    disconnect() {
      if (!this._connected) throw makeNodeError('ERR_SOCKET_DGRAM_NOT_CONNECTED', 'Not connected');
      this._connecting = false;
      this._connected = false;
      this._remoteAddress = null;
    }

    sendto(buffer, offset, length, port, address, callback) {
      if (typeof offset !== 'number') {
        throw makeNodeError('ERR_INVALID_ARG_TYPE', `The "offset" argument must be of type number.${fmtNetReceived(offset)}`, TypeError);
      }
      if (typeof length !== 'number') {
        throw makeNodeError('ERR_INVALID_ARG_TYPE', `The "length" argument must be of type number.${fmtNetReceived(length)}`, TypeError);
      }
      if (typeof port !== 'number') {
        throw makeNodeError('ERR_INVALID_ARG_TYPE', `The "port" argument must be of type number.${fmtNetReceived(port)}`, TypeError);
      }
      if (typeof address !== 'string') {
        throw makeNodeError('ERR_INVALID_ARG_TYPE', `The "address" argument must be of type string.${fmtNetReceived(address)}`, TypeError);
      }
      return this.send(buffer, offset, length, port, address, callback);
    }

    emit(...args) {
      if (this._alsSnap) return this._alsSnap.call(this, super.emit, ...args);
      return super.emit(...args);
    }

    send(msg, offset, length, port, address, cb) {
      if (typeof offset === 'function') offset = _alsBind(offset);
      else if (typeof length === 'function') length = _alsBind(length);
      else if (typeof port === 'function') port = _alsBind(port);
      else if (typeof address === 'function') address = _alsBind(address);
      else if (typeof cb === 'function') cb = _alsBind(cb);
      if (this._closed || this._fd < 0) {
        const err = makeNodeError('ERR_SOCKET_DGRAM_NOT_RUNNING', 'Not running');
        const lastArg = arguments[arguments.length - 1];
        if (typeof lastArg === 'function') { queueMicrotask(() => lastArg(err)); return; }
        throw err;
      }

      let buf;
      let off = 0;
      let len = 0;
      let targetPort;
      let targetAddr;
      let callback;

      const checkConnectedArgs = () => {
        if (this._connected && (targetPort !== undefined || targetAddr !== undefined)) {
          throw makeNodeError('ERR_SOCKET_DGRAM_IS_CONNECTED', 'Already connected');
        }
      };

      const toDgramBuf = (val) => {
        if (typeof val === 'string' || ArrayBuffer.isView(val)) return toBytes(val);
        const rec = val === undefined ? 'undefined' : (val === null ? 'null' : `type ${typeof val} (${String(val)})`);
        throw makeNodeError('ERR_INVALID_ARG_TYPE', `The "buffer" argument must be of type string, Buffer, TypedArray, or DataView. Received ${rec}`, TypeError);
      };

      if (Array.isArray(msg)) {
        const parts = [];
        for (let i = 0; i < msg.length; i++) {
          const item = msg[i];
          if (typeof item === 'string' || ArrayBuffer.isView(item)) {
            parts.push(toBytes(item));
          } else {
            throw makeNodeError('ERR_INVALID_ARG_TYPE', 'The "buffer list arguments" argument must be of type string, Buffer, TypedArray, or DataView. Received an instance of Array', TypeError);
          }
        }
        buf = Buffer.concat(parts);
        len = buf.byteLength;
        const rest = Array.prototype.slice.call(arguments, 1);
        if (rest.length > 0 && typeof rest[rest.length - 1] === 'function') callback = rest.pop();
        if (rest.length >= 1 && rest[0] !== undefined) targetPort = rest[0];
        if (rest.length >= 2 && rest[1] !== undefined) targetAddr = rest[1];
        checkConnectedArgs();
        if (!this._connected) {
          targetPort = targetPort !== undefined ? validatePort(targetPort, 'port', false) : 0;
          targetAddr = (targetAddr !== undefined && targetAddr !== null) ? String(targetAddr) : '';
        }
      } else {
        buf = toDgramBuf(msg);
        if (typeof offset === 'number' && typeof length === 'number') {
          const rest = Array.prototype.slice.call(arguments, 3);
          if (rest.length > 0 && typeof rest[rest.length - 1] === 'function') callback = rest.pop();
          if (rest.length >= 1 && rest[0] !== undefined) targetPort = rest[0];
          if (rest.length >= 2 && rest[1] !== undefined) targetAddr = rest[1];
          checkConnectedArgs();
          off = offset;
          len = length;
          if (off < 0 || off > buf.byteLength) throw makeNodeError('ERR_BUFFER_OUT_OF_BOUNDS', '"offset" is outside of buffer bounds', RangeError);
          if (len < 0 || off + len > buf.byteLength) throw makeNodeError('ERR_BUFFER_OUT_OF_BOUNDS', '"length" is outside of buffer bounds', RangeError);
          if (!this._connected) {
            targetPort = targetPort !== undefined ? validatePort(targetPort, 'port', false) : 0;
            targetAddr = (targetAddr !== undefined && targetAddr !== null) ? String(targetAddr) : '';
          }
        } else {
          off = 0;
          len = buf.byteLength;
          const rest = Array.prototype.slice.call(arguments, 1);
          if (rest.length > 0 && typeof rest[rest.length - 1] === 'function') callback = rest.pop();
          if (rest.length >= 1 && rest[0] !== undefined) targetPort = rest[0];
          if (rest.length >= 2 && rest[1] !== undefined) targetAddr = rest[1];
          checkConnectedArgs();
          if (!this._connected) {
            targetPort = targetPort !== undefined ? validatePort(targetPort, 'port', false) : 0;
            targetAddr = (targetAddr !== undefined && targetAddr !== null) ? String(targetAddr) : '';
          }
        }
      }

      if (!this._connected) {
        if (!targetPort) throw makeNodeError('ERR_SOCKET_BAD_PORT', 'Port must be specified', RangeError);
        if (!targetAddr) targetAddr = this._family === 6 ? '::1' : '127.0.0.1';
      } else {
        targetPort = 0;
        targetAddr = '';
      }

      const handle = this[kDgramStateSymbol] && this[kDgramStateSymbol].handle;
      const reportSendErr = (err) => {
        if (typeof callback === 'function') queueMicrotask(() => callback(err));
        else queueMicrotask(() => this.emit('error', err));
      };
      const doActualSend = (resolvedAddr) => {
        if (this._closed || this._fd < 0) {
          reportSendErr(makeNodeError('ERR_SOCKET_DGRAM_NOT_RUNNING', 'Not running'));
          return;
        }
        if (!this._bound) {
          const bres = parseJson(native.udpBind(this._fd, this._family === 6 ? '::' : '0.0.0.0', 0, this._family, this._dgramReuseAddr, this._dgramReusePort));
          if (bres && !bres.errno) {
            this._bound = true;
            this._address = { address: bres.address, family: bres.family, port: bres.port };
            this._ensureRegistered();
            queueMicrotask(() => { if (!this._closed) this.emit('listening'); });
          }
        }
        let n;
        try {
          if (handle && handle.socket && typeof handle.socket.send === 'function') {
            n = handle.socket.send(buf, off, len, this._connected ? 0 : targetPort, resolvedAddr);
          } else {
            n = native.udpSendTo(this._fd, buf, off, len, resolvedAddr, this._connected ? 0 : targetPort, this._family);
          }
        } catch (thrown) {
          const e = thrown && typeof thrown === 'object' ? thrown : new Error(String(thrown));
          if (e.address === undefined) e.address = resolvedAddr;
          if (e.port === undefined) e.port = targetPort;
          if (e.syscall && e.code) e.message = `${e.syscall} ${e.code} ${e.address}:${e.port}`;
          reportSendErr(e);
          return;
        }
        scheduleBurst();
        if (typeof n === 'number' && n < 0) {
          const err = makeSysError(n, 'send', { address: resolvedAddr, port: targetPort });
          reportSendErr(err);
          return;
        }
        if (typeof callback === 'function') {
          queueMicrotask(() => callback(null, typeof n === 'number' ? n : len));
        }
      };
      const hasCustomLookup = Boolean(handle && typeof handle.lookup === 'function' && handle.lookup !== handle._defaultLookup);
      if (!this._connected && targetAddr && (hasCustomLookup || !this._isValidIpAddr(targetAddr))) {
        const st = this[kDgramStateSymbol];
        if (st) {
          if (!Array.isArray(st.queue)) st.queue = [];
          st.queue.push(doActualSend);
        }
        handle.lookup(targetAddr, (err, ip) => {
          if (err) {
            if (typeof callback === 'function') {
              if (st) st.queue = undefined;
              callback(err);
            } else {
              if (st && typeof EventEmitter.errorMonitor === 'symbol') {
                this.once(EventEmitter.errorMonitor, () => { st.queue = undefined; });
              }
              this.emit('error', err);
              if (st) st.queue = undefined;
            }
            return;
          }
          if (st) st.queue = undefined;
          doActualSend(ip || targetAddr);
        });
      } else {
        doActualSend(targetAddr);
      }
    }

    address() {
      if (this._closed || this._fd < 0) {
        throw makeNodeError('ERR_SOCKET_DGRAM_NOT_RUNNING', 'Not running');
      }
      if (!this._bound) {
        throw makeSysError('EBADF', 'getsockname');
      }
      return this._address;
    }

    remoteAddress() {
      if (!this._connected || !this._remoteAddress) {
        throw makeNodeError('ERR_SOCKET_DGRAM_NOT_CONNECTED', 'Not connected');
      }
      return this._remoteAddress;
    }

    close(cb) {
      if (this._closed || this._fd < 0) {
        throw makeNodeError('ERR_SOCKET_DGRAM_NOT_RUNNING', 'Not running');
      }
      if (typeof cb === 'function') this.once('close', cb);
      if (this._signal && this._onSignalAbort) {
        this._signal.removeEventListener('abort', this._onSignalAbort);
        this._signal = null;
        this._onSignalAbort = null;
      }
      this._closed = true;
      this._bound = false;
      this._connecting = false;
      this._connected = false;
      const fd = this._fd;
      this._fd = -1;
      unregisterFd(fd);
      native.close(fd);
      queueMicrotask(() => this.emit('close'));
      return this;
    }

    [Symbol.asyncDispose]() {
      if (this._closed || this._fd < 0) return Promise.resolve();
      return new Promise((resolve) => this.close(resolve));
    }

    setBroadcast(flag) {
      if (this._closed || this._fd < 0) throw makeNodeError('ERR_SOCKET_DGRAM_NOT_RUNNING', 'Not running');
      if (!this._bound) throw makeSysError('EBADF', 'setBroadcast');
      native.setOpt(this._fd, 'broadcast', flag ? 1 : 0);
    }

    setTTL(ttl) {
      if (this._closed || this._fd < 0) throw makeNodeError('ERR_SOCKET_DGRAM_NOT_RUNNING', 'Not running');
      if (typeof ttl !== 'number') {
        throw makeNodeError('ERR_INVALID_ARG_TYPE', `The "ttl" argument must be of type number.${fmtNetReceived(ttl)}`, TypeError);
      }
      if (!Number.isFinite(ttl) || ttl < 1 || ttl > 255) {
        throw makeSysError('EINVAL', 'setTTL');
      }
      native.setOpt(this._fd, 'ttl', ttl);
      return ttl;
    }

    setMulticastTTL(ttl) {
      if (this._closed || this._fd < 0) throw makeNodeError('ERR_SOCKET_DGRAM_NOT_RUNNING', 'Not running');
      if (typeof ttl !== 'number') {
        throw makeNodeError('ERR_INVALID_ARG_TYPE', `The "ttl" argument must be of type number.${fmtNetReceived(ttl)}`, TypeError);
      }
      if (!Number.isFinite(ttl) || ttl < 1 || ttl > 255) {
        throw makeSysError('EINVAL', 'setMulticastTTL');
      }
      return ttl;
    }
    setMulticastLoopback(flag) {
      if (this._closed || this._fd < 0) throw makeNodeError('ERR_SOCKET_DGRAM_NOT_RUNNING', 'Not running');
      if (!this._bound) throw makeSysError('EBADF', 'setMulticastLoopback');
      return flag;
    }
    setMulticastInterface(iface) {
      if (this._closed || this._fd < 0) throw makeNodeError('ERR_SOCKET_DGRAM_NOT_RUNNING', 'Not running');
      if (typeof iface !== 'string') {
        throw makeNodeError('ERR_INVALID_ARG_TYPE', `The "interfaceAddress" argument must be of type string.${fmtNetReceived(iface)}`, TypeError);
      }
      if (this._type === 'udp6') {
        if (iface.length === 0) throw makeSysError('EINVAL', 'setMulticastInterface');
        const stripped = iface.split('%')[0];
        const isV6 = builtins.net && typeof builtins.net.isIPv6 === 'function' ? builtins.net.isIPv6(stripped) : stripped.includes(':');
        if (!isV6) throw makeSysError('EINVAL', 'setMulticastInterface');
        return;
      }
      const isV4 = builtins.net && typeof builtins.net.isIPv4 === 'function'
        ? builtins.net.isIPv4(iface)
        : (iface.split('.').length === 4 && iface.split('.').every((p) => /^\d+$/.test(p) && Number(p) >= 0 && Number(p) <= 255));
      if (!isV4) throw makeSysError('EINVAL', 'setMulticastInterface');
      if (this._isValidMulticastAddr(iface)) throw makeSysError('EADDRNOTAVAIL', 'setMulticastInterface');
    }
    _isValidIpAddr(addr) {
      if (typeof addr !== 'string' || !addr.length) return false;
      if (builtins.net && typeof builtins.net.isIP === 'function') return builtins.net.isIP(addr) !== 0;
      const parts = addr.split('.');
      if (parts.length === 4 && parts.every((p) => /^\d+$/.test(p) && Number(p) >= 0 && Number(p) <= 255)) return true;
      return addr.includes(':');
    }
    _isValidMulticastAddr(addr) {
      if (!this._isValidIpAddr(addr)) return false;
      if (addr.includes(':')) {
        return /^ff[0-9a-f]{2}:/i.test(addr.trim());
      }
      const firstOctet = Number(addr.split('.')[0]);
      return Number.isInteger(firstOctet) && firstOctet >= 224 && firstOctet <= 239;
    }
    addMembership(multicastAddress, interfaceAddress) {
      if (this._closed || this._fd < 0) throw makeNodeError('ERR_SOCKET_DGRAM_NOT_RUNNING', 'Not running');
      if (!multicastAddress) throw makeNodeError('ERR_MISSING_ARGS', 'The "multicastAddress" argument must be specified', TypeError);
      if (!this._isValidMulticastAddr(multicastAddress)) throw makeSysError('EINVAL', 'addMembership');
    }
    dropMembership(multicastAddress, interfaceAddress) {
      if (this._closed || this._fd < 0) throw makeNodeError('ERR_SOCKET_DGRAM_NOT_RUNNING', 'Not running');
      if (!multicastAddress) throw makeNodeError('ERR_MISSING_ARGS', 'The "multicastAddress" argument must be specified', TypeError);
      if (!this._isValidMulticastAddr(multicastAddress)) throw makeSysError('EINVAL', 'dropMembership');
    }
    addSourceSpecificMembership(sourceAddress, groupAddress, multicastInterface) {
      if (this._closed || this._fd < 0) throw makeNodeError('ERR_SOCKET_DGRAM_NOT_RUNNING', 'Not running');
      if (typeof sourceAddress !== 'string') throw makeNodeError('ERR_INVALID_ARG_TYPE', `The "sourceAddress" argument must be of type string.${fmtNetReceived(sourceAddress)}`, TypeError);
      if (typeof groupAddress !== 'string') throw makeNodeError('ERR_INVALID_ARG_TYPE', `The "groupAddress" argument must be of type string.${fmtNetReceived(groupAddress)}`, TypeError);
      if (multicastInterface !== undefined && typeof multicastInterface !== 'string') throw makeNodeError('ERR_INVALID_ARG_TYPE', `The "multicastInterface" argument must be of type string.${fmtNetReceived(multicastInterface)}`, TypeError);
      if (!this._isValidIpAddr(sourceAddress) || !this._isValidIpAddr(groupAddress)) throw makeSysError('EINVAL', 'addSourceSpecificMembership');
    }
    dropSourceSpecificMembership(sourceAddress, groupAddress, multicastInterface) {
      if (this._closed || this._fd < 0) throw makeNodeError('ERR_SOCKET_DGRAM_NOT_RUNNING', 'Not running');
      if (typeof sourceAddress !== 'string') throw makeNodeError('ERR_INVALID_ARG_TYPE', `The "sourceAddress" argument must be of type string.${fmtNetReceived(sourceAddress)}`, TypeError);
      if (typeof groupAddress !== 'string') throw makeNodeError('ERR_INVALID_ARG_TYPE', `The "groupAddress" argument must be of type string.${fmtNetReceived(groupAddress)}`, TypeError);
      if (multicastInterface !== undefined && typeof multicastInterface !== 'string') throw makeNodeError('ERR_INVALID_ARG_TYPE', `The "multicastInterface" argument must be of type string.${fmtNetReceived(multicastInterface)}`, TypeError);
      if (!this._isValidIpAddr(sourceAddress) || !this._isValidIpAddr(groupAddress)) throw makeSysError('EINVAL', 'dropSourceSpecificMembership');
    }
    setRecvBufferSize(size) {
      if (this._closed || this._fd < 0) throw makeNodeError('ERR_SOCKET_DGRAM_NOT_RUNNING', 'Not running');
      if (typeof size !== 'number' || !Number.isInteger(size) || size <= 0) {
        throw makeNodeError('ERR_SOCKET_BAD_BUFFER_SIZE', 'Buffer size must be a positive integer', TypeError);
      }
      if (!this._bound) throw makeNodeError('ERR_SOCKET_BUFFER_SIZE', 'Could not set recv buffer size');
      this._recvBufSize = size;
      native.setOpt(this._fd, 'recvBufSize', size);
    }
    setSendBufferSize(size) {
      if (this._closed || this._fd < 0) throw makeNodeError('ERR_SOCKET_DGRAM_NOT_RUNNING', 'Not running');
      if (typeof size !== 'number' || !Number.isInteger(size) || size <= 0) {
        throw makeNodeError('ERR_SOCKET_BAD_BUFFER_SIZE', 'Buffer size must be a positive integer', TypeError);
      }
      if (!this._bound) throw makeNodeError('ERR_SOCKET_BUFFER_SIZE', 'Could not set send buffer size');
      this._sendBufSize = size;
      native.setOpt(this._fd, 'sendBufSize', size);
    }
    getRecvBufferSize() {
      if (this._closed || this._fd < 0) throw makeNodeError('ERR_SOCKET_DGRAM_NOT_RUNNING', 'Not running');
      if (!this._bound) throw makeNodeError('ERR_SOCKET_BUFFER_SIZE', 'Could not get recv buffer size');
      return this._recvBufSize;
    }
    getSendBufferSize() {
      if (this._closed || this._fd < 0) throw makeNodeError('ERR_SOCKET_DGRAM_NOT_RUNNING', 'Not running');
      if (!this._bound) throw makeNodeError('ERR_SOCKET_BUFFER_SIZE', 'Could not get send buffer size');
      return this._sendBufSize;
    }
    getSendQueueSize() {
      if (this._closed || this._fd < 0) throw makeNodeError('ERR_SOCKET_DGRAM_NOT_RUNNING', 'Not running');
      return 0;
    }
    getSendQueueCount() {
      if (this._closed || this._fd < 0) throw makeNodeError('ERR_SOCKET_DGRAM_NOT_RUNNING', 'Not running');
      return 0;
    }

    ref() { this._refd = true; syncTimerRef(); return this; }
    unref() { this._refd = false; syncTimerRef(); return this; }
  }

  const dgramWarned = new Set();
  function emitDgramDep0112(label) {
    if (dgramWarned.has(label)) return;
    dgramWarned.add(label);
    if (globalThis.process && typeof globalThis.process.emitWarning === 'function') {
      globalThis.process.emitWarning(`Socket.prototype.${label} is deprecated`, 'DeprecationWarning', 'DEP0112');
    }
  }
  for (const [prop, backing] of [
    ['_handle', '_dgramHandle'],
    ['_receiving', '_dgramReceiving'],
    ['_bindState', '_dgramBindState'],
    ['_queue', '_dgramQueue'],
    ['_reuseAddr', '_dgramReuseAddr'],
  ]) {
    Object.defineProperty(DgramSocket.prototype, prop, {
      configurable: true,
      get() {
        emitDgramDep0112(prop);
        return prop === '_handle' ? (this._dgramHandle !== undefined ? this._dgramHandle : this[kDgramStateSymbol].handle) : this[backing];
      },
      set(val) {
        emitDgramDep0112(prop);
        this[backing] = val;
      },
    });
  }
  DgramSocket.prototype._healthCheck = function _healthCheck() {
    emitDgramDep0112('_healthCheck()');
  };
  DgramSocket.prototype._stopReceiving = function _stopReceiving() {
    emitDgramDep0112('_stopReceiving()');
    this._dgramReceiving = false;
  };

  function CallableDgramSocket(typeOrOpts, listener) {
    return Reflect.construct(DgramSocket, [typeOrOpts, listener], new.target || CallableDgramSocket);
  }
  CallableDgramSocket.prototype = DgramSocket.prototype;
  Object.setPrototypeOf(CallableDgramSocket, DgramSocket);

  const dgramApi = {
    Socket: CallableDgramSocket,
    createSocket(typeOrOpts, callback) {
      return new DgramSocket(typeOrOpts, callback);
    },
  };
  builtins.dgram = dgramApi;
  builtins['node:dgram'] = dgramApi;

  // Lightweight node:cluster primary-process surface (only if not already registered)
  if (!Object.getOwnPropertyDescriptor(builtins, 'cluster')) {
    const clusterMod = new EventEmitter();
    clusterMod.isPrimary = true;
    clusterMod.isMaster = true;
    clusterMod.isWorker = false;
    clusterMod.SCHED_NONE = 1;
    clusterMod.SCHED_RR = 2;
    clusterMod.schedulingPolicy = 2;
    clusterMod.workers = {};
    clusterMod.settings = {};
    clusterMod.setupPrimary = function(settings) { Object.assign(clusterMod.settings, settings || {}); };
    clusterMod.setupMaster = clusterMod.setupPrimary;
    clusterMod.disconnect = function(cb) { if (typeof cb === 'function') queueMicrotask(cb); };
    clusterMod.fork = function() {
      const w = new EventEmitter();
      w.id = Object.keys(clusterMod.workers).length + 1;
      w.isDead = () => false;
      w.isConnected = () => true;
      w.kill = () => {};
      w.disconnect = () => {};
      w.send = () => false;
      clusterMod.workers[w.id] = w;
      return w;
    };
    builtins.cluster = clusterMod;
    builtins['node:cluster'] = clusterMod;
  }

  // Augment node:net with SocketAddress (#1154)
  if (builtins.net && typeof builtins.net.SocketAddress !== 'function') {
    function parseIpv4Part(part) {
      if (!part.length) return -1;
      if (/^0[xX][0-9a-fA-F]*$/.test(part)) {
        if (part.length === 2) return 0;
        return parseInt(part.slice(2), 16);
      }
      if (/^0[0-7]+$/.test(part)) return parseInt(part, 8);
      if (/^\d+$/.test(part)) return parseInt(part, 10);
      return -1;
    }
    function parseFlexibleIpv4(raw) {
      if (!raw || raw.startsWith('.') || raw.endsWith('..')) return null;
      const parts = raw.endsWith('.') ? raw.slice(0, -1).split('.') : raw.split('.');
      if (parts.length === 0 || parts.length > 4) return null;
      const nums = [];
      for (let i = 0; i < parts.length; i++) {
        const n = parseIpv4Part(parts[i]);
        if (n < 0 || !Number.isFinite(n)) return null;
        nums.push(n);
      }
      for (let i = 0; i < nums.length - 1; i++) {
        if (nums[i] > 255) return null;
      }
      const last = nums[nums.length - 1];
      const maxLast = Math.pow(256, 5 - nums.length);
      if (last >= maxLast) return null;
      let val = last;
      for (let i = 0; i < nums.length - 1; i++) {
        val += nums[i] * Math.pow(256, 3 - i);
      }
      return `${(val >>> 24) & 255}.${(val >>> 16) & 255}.${(val >>> 8) & 255}.${val & 255}`;
    }
    function normalizeIpv6(raw) {
      if (!builtins.net.isIPv6(raw)) return null;
      const pct = raw.indexOf('%');
      const zone = pct !== -1 ? raw.slice(pct) : '';
      const addr = pct !== -1 ? raw.slice(0, pct) : raw;
      const halves = addr.split('::');
      if (halves.length > 2) return null;
      const parseSide = (side) => {
        if (!side) return [];
        const segs = side.split(':');
        const out = [];
        for (let i = 0; i < segs.length; i++) {
          const seg = segs[i];
          if (seg.includes('.') && i === segs.length - 1) {
            const p4 = seg.split('.').map(Number);
            if (p4.length !== 4 || p4.some((x) => !Number.isInteger(x) || x < 0 || x > 255)) return null;
            out.push((p4[0] << 8) | p4[1], (p4[2] << 8) | p4[3]);
          } else {
            if (!/^[0-9a-fA-F]{1,4}$/.test(seg)) return null;
            out.push(parseInt(seg, 16));
          }
        }
        return out;
      };
      const left = parseSide(halves[0]);
      const right = halves.length === 2 ? parseSide(halves[1]) : [];
      if (!left || !right) return null;
      let groups;
      if (halves.length === 2) {
        const fill = 8 - left.length - right.length;
        if (fill < 1) return null;
        groups = left.concat(new Array(fill).fill(0), right);
      } else {
        if (left.length !== 8) return null;
        groups = left;
      }
      let bestStart = -1, bestLen = 0, curStart = -1, curLen = 0;
      for (let i = 0; i < 8; i++) {
        if (groups[i] === 0) {
          if (curStart === -1) { curStart = i; curLen = 1; } else { curLen++; }
          if (curLen > bestLen) { bestStart = curStart; bestLen = curLen; }
        } else {
          curStart = -1; curLen = 0;
        }
      }
      if (bestLen < 2) bestStart = -1;
      const hex = groups.map((g) => g.toString(16));
      if (bestStart === -1) return hex.join(':') + zone;
      const before = hex.slice(0, bestStart).join(':');
      const after = hex.slice(bestStart + bestLen).join(':');
      return `${before}::${after}${zone}`;
    }
    class SocketAddress {
      constructor(options = {}) {
        if (options !== undefined && (options === null || typeof options !== 'object')) {
          throw makeNodeError('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${fmtNetReceived(options)}`, TypeError);
        }
        const opts = options || {};
        let family = 'ipv4';
        if (opts.family !== undefined) {
          if (typeof opts.family !== 'string') {
            throw makeNodeError('ERR_INVALID_ARG_VALUE', `The property 'options.family' is invalid.${fmtNetReceived(opts.family)}`, TypeError);
          }
          family = opts.family.toLowerCase();
          if (family !== 'ipv4' && family !== 'ipv6') {
            throw makeNodeError('ERR_INVALID_ARG_VALUE', `Invalid SocketAddress family: ${family}`, TypeError);
          }
        }
        let address;
        if (opts.address !== undefined) {
          if (typeof opts.address !== 'string') {
            throw makeNodeError('ERR_INVALID_ARG_TYPE', `The "options.address" property must be of type string.${fmtNetReceived(opts.address)}`, TypeError);
          }
          address = opts.address;
        } else {
          address = family === 'ipv6' ? '::' : '127.0.0.1';
        }
        if (family === 'ipv6') {
          const norm6 = normalizeIpv6(address);
          if (!norm6) {
            throw makeNodeError('ERR_INVALID_ADDRESS', `Invalid ${family} address: ${address}`, Error);
          }
          address = norm6;
        } else if (!builtins.net.isIPv4(address)) {
          throw makeNodeError('ERR_INVALID_ADDRESS', `Invalid ${family} address: ${address}`, Error);
        }
        let port = 0;
        if (opts.port !== undefined) {
          if (typeof opts.port !== 'number' || !Number.isInteger(opts.port) || opts.port < 0 || opts.port > 65535) {
            throw makeNodeError('ERR_SOCKET_BAD_PORT', `Invalid port: ${opts.port}`, RangeError);
          }
          port = opts.port;
        }
        let flowlabel = 0;
        if (opts.flowlabel !== undefined) {
          if (typeof opts.flowlabel !== 'number' || !Number.isInteger(opts.flowlabel) || opts.flowlabel < 0 || opts.flowlabel > 0xfffff) {
            throw makeNodeError('ERR_OUT_OF_RANGE', `The value of "options.flowlabel" is out of range. It must be >= 0 and <= 1048575. Received ${opts.flowlabel}`, RangeError);
          }
          flowlabel = opts.flowlabel;
        }
        Object.defineProperties(this, {
          address: { value: address, enumerable: true, configurable: true },
          family: { value: family, enumerable: true, configurable: true },
          flowlabel: { value: flowlabel, enumerable: true, configurable: true },
          port: { value: port, enumerable: true, configurable: true },
        });
      }
      static parse(input) {
        if (typeof input !== 'string') return undefined;
        const s = input.trim();
        if (!s) return undefined;
        let address = s;
        let port = 0;
        let family = 'ipv4';
        if (s.startsWith('[')) {
          const close = s.indexOf(']');
          if (close === -1) return undefined;
          address = s.slice(1, close);
          family = 'ipv6';
          const tail = s.slice(close + 1);
          if (tail.length > 0) {
            if (!tail.startsWith(':') || !/^\d+$/.test(tail.slice(1))) return undefined;
            port = Number(tail.slice(1));
          }
        } else {
          const firstColon = s.indexOf(':');
          const lastColon = s.lastIndexOf(':');
          if (firstColon !== -1 && firstColon === lastColon) {
            address = s.slice(0, firstColon);
            const pStr = s.slice(firstColon + 1);
            if (!/^\d+$/.test(pStr)) return undefined;
            port = Number(pStr);
          } else if (firstColon !== -1) {
            family = 'ipv6';
          }
        }
        if (family === 'ipv4') {
          const norm4 = parseFlexibleIpv4(address);
          if (!norm4) return undefined;
          address = norm4;
        }
        try { return new SocketAddress({ address, family, port }); }
        catch { return undefined; }
      }
      static isSocketAddress(value) {
        return value instanceof SocketAddress;
      }
    }
    builtins.net.SocketAddress = SocketAddress;
    if (builtins['node:net']) builtins['node:net'].SocketAddress = SocketAddress;
  }

  // Augment node:net with full BlockList (IPv4/IPv6 address, range, CIDR subnet, isBlockList, JSON)
  if (builtins.net && (!builtins.net.BlockList || typeof builtins.net.BlockList.isBlockList !== 'function')) {
    const SocketAddressCtor = builtins.net.SocketAddress;
    const kBlockListRules = Symbol('kBlockListRules');

    function parseIPv4ToBigInt(addr) {
      const parts = addr.split('.');
      if (parts.length !== 4) return null;
      let val = 0n;
      for (let i = 0; i < 4; i++) {
        const p = parts[i];
        if (!/^\d{1,3}$/.test(p) || (p.length > 1 && p[0] === '0')) return null;
        const n = Number(p);
        if (n < 0 || n > 255) return null;
        val = (val << 8n) | BigInt(n);
      }
      return val;
    }

    function formatIPv4FromBigInt(val) {
      return [
        Number((val >> 24n) & 0xffn),
        Number((val >> 16n) & 0xffn),
        Number((val >> 8n) & 0xffn),
        Number(val & 0xffn),
      ].join('.');
    }

    function parseIPv6ToBigInt(addr) {
      const pct = addr.indexOf('%');
      let s = pct !== -1 ? addr.slice(0, pct) : addr;
      if (s.length === 0) return null;
      // Handle embedded IPv4 tail (e.g. ::ffff:127.0.0.1)
      const lastColon = s.lastIndexOf(':');
      if (lastColon !== -1 && s.indexOf('.', lastColon) !== -1) {
        const v4 = parseIPv4ToBigInt(s.slice(lastColon + 1));
        if (v4 === null) return null;
        const hi = Number((v4 >> 16n) & 0xffffn).toString(16);
        const lo = Number(v4 & 0xffffn).toString(16);
        s = s.slice(0, lastColon + 1) + hi + ':' + lo;
      }
      const dblIdx = s.indexOf('::');
      if (dblIdx !== -1 && s.indexOf('::', dblIdx + 2) !== -1) return null;
      let head = [];
      let tail = [];
      if (dblIdx !== -1) {
        const left = s.slice(0, dblIdx);
        const right = s.slice(dblIdx + 2);
        head = left.length ? left.split(':') : [];
        tail = right.length ? right.split(':') : [];
        if (head.length + tail.length > 7) return null;
      } else {
        head = s.split(':');
        if (head.length !== 8) return null;
      }
      const missing = 8 - head.length - tail.length;
      const groups = [];
      for (let i = 0; i < head.length; i++) groups.push(head[i]);
      for (let i = 0; i < missing; i++) groups.push('0');
      for (let i = 0; i < tail.length; i++) groups.push(tail[i]);
      if (groups.length !== 8) return null;
      let val = 0n;
      for (let i = 0; i < 8; i++) {
        const g = groups[i];
        if (!/^[0-9a-fA-F]{1,4}$/.test(g)) return null;
        val = (val << 16n) | BigInt(parseInt(g, 16));
      }
      return val;
    }

    function formatIPv6FromBigInt(val) {
      const groups = new Array(8);
      for (let i = 7; i >= 0; i--) {
        groups[i] = Number((val >> BigInt((7 - i) * 16)) & 0xffffn);
      }
      // RFC 5952 longest run of >= 2 zero groups
      let bestStart = -1;
      let bestLen = 0;
      let curStart = -1;
      let curLen = 0;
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
      if (bestLen < 2) bestStart = -1;
      let out = '';
      for (let i = 0; i < 8; i++) {
        if (i === bestStart) {
          out += '::';
          i += bestLen - 1;
          continue;
        }
        if (out.length > 0 && !out.endsWith(':')) out += ':';
        out += groups[i].toString(16);
      }
      return out;
    }

    const IPV4_MAPPED_PREFIX = 0xffffn << 32n;
    const IPV4_MAPPED_MASK = ~0xffffffffn & ((1n << 128n) - 1n);

    function toComparablePair(val, family) {
      // Returns { v4: BigInt | null, v6: BigInt } so IPv4-mapped IPv6 matches IPv4 rules seamlessly
      if (family === 'ipv4') {
        return { v4: val, v6: IPV4_MAPPED_PREFIX | val };
      }
      const isMapped = (val & IPV4_MAPPED_MASK) === IPV4_MAPPED_PREFIX;
      return { v4: isMapped ? (val & 0xffffffffn) : null, v6: val };
    }

    function resolveBlockListAddr(address, type, argName) {
      if (SocketAddressCtor && address instanceof SocketAddressCtor) {
        const fam = address.family;
        const val = fam === 'ipv4' ? parseIPv4ToBigInt(address.address) : parseIPv6ToBigInt(address.address);
        if (val === null) throw makeNodeError('ERR_INVALID_ADDRESS', 'Invalid socket address', Error);
        return { family: fam, value: val, text: fam === 'ipv4' ? formatIPv4FromBigInt(val) : formatIPv6FromBigInt(val) };
      }
      if (typeof address !== 'string') {
        throw makeNodeError('ERR_INVALID_ARG_TYPE', `The "${argName}" argument must be of type string or an instance of SocketAddress.`, TypeError);
      }
      if (type !== undefined && typeof type !== 'string') {
        throw makeNodeError('ERR_INVALID_ARG_TYPE', `The "type" argument must be of type string.${fmtNetReceived(type)}`, TypeError);
      }
      const fam = type === undefined ? 'ipv4' : type.toLowerCase();
      if (fam !== 'ipv4' && fam !== 'ipv6') {
        throw makeNodeError('ERR_INVALID_ARG_VALUE', `The argument 'type' must be 'ipv4' or 'ipv6'. Received '${type}'`, TypeError);
      }
      const val = fam === 'ipv4' ? parseIPv4ToBigInt(address) : parseIPv6ToBigInt(address);
      if (val === null) throw makeNodeError('ERR_INVALID_ADDRESS', 'Invalid socket address', Error);
      return { family: fam, value: val, text: fam === 'ipv4' ? formatIPv4FromBigInt(val) : formatIPv6FromBigInt(val) };
    }

    class BlockList {
      constructor() {
        this[kBlockListRules] = [];
      }
      static isBlockList(value) {
        return Boolean(value && typeof value === 'object' && Array.isArray(value[kBlockListRules]));
      }
      [Symbol.for('home.cloneBlockList')]() {
        const cloned = new BlockList();
        cloned[kBlockListRules] = this[kBlockListRules];
        return cloned;
      }
      addAddress(address, type = 'ipv4') {
        const parsed = resolveBlockListAddr(address, SocketAddressCtor && address instanceof SocketAddressCtor ? undefined : type, 'address');
        this[kBlockListRules].push({
          kind: 'address',
          family: parsed.family,
          value: parsed.value,
          label: `Address: ${parsed.family === 'ipv4' ? 'IPv4' : 'IPv6'} ${parsed.text}`,
        });
      }
      addRange(start, end, type = 'ipv4') {
        const isSAStart = Boolean(SocketAddressCtor && start instanceof SocketAddressCtor);
        const isSAEnd = Boolean(SocketAddressCtor && end instanceof SocketAddressCtor);
        const pStart = resolveBlockListAddr(start, isSAStart ? undefined : type, 'start');
        const pEnd = resolveBlockListAddr(end, isSAEnd ? undefined : (isSAStart ? pStart.family : type), 'end');
        if (pStart.family !== pEnd.family) {
          throw makeNodeError('ERR_INVALID_ARG_VALUE', 'The start and end addresses must be of the same IP family.', TypeError);
        }
        if (pStart.value > pEnd.value) {
          throw makeNodeError('ERR_INVALID_ARG_VALUE', "The argument 'start' must come before end.", TypeError);
        }
        this[kBlockListRules].push({
          kind: 'range',
          family: pStart.family,
          start: pStart.value,
          end: pEnd.value,
          label: `Range: ${pStart.family === 'ipv4' ? 'IPv4' : 'IPv6'} ${pStart.text}-${pEnd.text}`,
        });
      }
      addSubnet(netAddr, prefix, type = 'ipv4') {
        const isSA = Boolean(SocketAddressCtor && netAddr instanceof SocketAddressCtor);
        const parsed = resolveBlockListAddr(netAddr, isSA ? undefined : type, 'network');
        if (typeof prefix !== 'number') {
          throw makeNodeError('ERR_INVALID_ARG_TYPE', 'The "prefix" argument must be of type number.', TypeError);
        }
        const maxBits = parsed.family === 'ipv4' ? 32 : 128;
        if (!Number.isInteger(prefix) || prefix < 0 || prefix > maxBits) {
          throw makeNodeError('ERR_OUT_OF_RANGE', `The value of "prefix" is out of range. It must be >= 0 and <= ${maxBits}. Received ${prefix}`, RangeError);
        }
        const shift = BigInt(maxBits - prefix);
        const allOnes = (1n << BigInt(maxBits)) - 1n;
        const mask = prefix === 0 ? 0n : (allOnes << shift) & allOnes;
        const network = parsed.value & mask;
        const netText = parsed.family === 'ipv4' ? formatIPv4FromBigInt(network) : formatIPv6FromBigInt(network);
        this[kBlockListRules].push({
          kind: 'subnet',
          family: parsed.family,
          network,
          mask,
          prefix,
          label: `Subnet: ${parsed.family === 'ipv4' ? 'IPv4' : 'IPv6'} ${netText}/${prefix}`,
        });
      }
      check(address, type = 'ipv4') {
        const isSA = Boolean(SocketAddressCtor && address instanceof SocketAddressCtor);
        let parsed;
        try {
          parsed = resolveBlockListAddr(address, isSA ? undefined : type, 'address');
        } catch (err) {
          if (err && err.code === 'ERR_INVALID_ADDRESS') return false;
          throw err;
        }
        const pair = toComparablePair(parsed.value, parsed.family);
        const rules = this[kBlockListRules];
        for (let i = 0; i < rules.length; i++) {
          const r = rules[i];
          const target = r.family === 'ipv4' ? pair.v4 : pair.v6;
          if (target === null) continue;
          if (r.kind === 'address') {
            if (target === r.value) return true;
          } else if (r.kind === 'range') {
            if (target >= r.start && target <= r.end) return true;
          } else if (r.kind === 'subnet') {
            if ((target & r.mask) === r.network) return true;
          }
        }
        return false;
      }
      get rules() {
        return this[kBlockListRules].map((r) => r.label).reverse();
      }
      toJSON() {
        return this.rules;
      }
      fromJSON(value) {
        let list = value;
        if (typeof list === 'string') {
          list = JSON.parse(list);
        }
        if (!Array.isArray(list)) {
          throw makeNodeError('ERR_INVALID_ARG_TYPE', 'The "value" argument must be an array of rule strings or a JSON string.', TypeError);
        }
        for (let i = 0; i < list.length; i++) {
          const item = list[i];
          if (typeof item !== 'string') {
            throw makeNodeError('ERR_INVALID_ARG_TYPE', 'BlockList rule entries must be strings.', TypeError);
          }
          const mAddr = /^Address:\s+(IPv4|IPv6)\s+(.+)$/i.exec(item);
          if (mAddr) { this.addAddress(mAddr[2].trim(), mAddr[1].toLowerCase()); continue; }
          const mRange = /^Range:\s+(IPv4|IPv6)\s+([^\s-]+)-([^\s-]+)$/i.exec(item);
          if (mRange) { this.addRange(mRange[2].trim(), mRange[3].trim(), mRange[1].toLowerCase()); continue; }
          const mSub = /^Subnet:\s+(IPv4|IPv6)\s+([^\s/]+)\/(\d+)$/i.exec(item);
          if (mSub) { this.addSubnet(mSub[2].trim(), Number(mSub[3]), mSub[1].toLowerCase()); continue; }
          throw makeNodeError('ERR_INVALID_ARG_VALUE', `Invalid BlockList rule: ${item}`, TypeError);
        }
      }
    }
    builtins.net.BlockList = BlockList;
    if (builtins['node:net']) builtins['node:net'].BlockList = BlockList;
  }

  // Augment node:dns with setServers/getServers and constants
  if (builtins.dns) {
    if (typeof builtins.dns.setServers !== 'function') {
      let dnsServers = ['127.0.0.1'];
      builtins.dns.getServers = () => dnsServers.slice();
      builtins.dns.setServers = (servers) => {
        if (!Array.isArray(servers)) throw makeNodeError('ERR_INVALID_ARG_TYPE', 'The "servers" argument must be an instance of Array.', TypeError);
        dnsServers = servers.map(String);
      };
    }
    const dnsConst = {
      ADDRCONFIG: 1024, V4MAPPED: 2048, ALL: 256,
      NODATA: 'ENODATA', FORMERR: 'EFORMERR', SERVFAIL: 'ESERVFAIL',
      NOTFOUND: 'ENOTFOUND', NOTIMP: 'ENOTIMP', REFUSED: 'EREFUSED',
      BADQUERY: 'EBADQUERY', BADNAME: 'EBADNAME', BADFAMILY: 'EBADFAMILY',
      BADRESP: 'EBADRESP', CONNREFUSED: 'ECONNREFUSED', TIMEOUT: 'ETIMEOUT',
      EOF: 'EOF', FILE: 'EFILE', NOMEM: 'ENOMEM', DESTRUCTION: 'EDESTRUCTION',
      BADSTR: 'EBADSTR', BADFLAGS: 'EBADFLAGS', NONAME: 'ENONAME',
      BADHINTS: 'EBADHINTS', NOTINITIALIZED: 'ENOTINITIALIZED',
      LOADIPHLPAPI: 'ELOADIPHLPAPI', ADDRGETNETWORKPARAMS: 'EADDRGETNETWORKPARAMS',
      CANCELLED: 'ECANCELLED',
    };
    const dnsKeys = Object.keys(dnsConst);
    for (let i = 0; i < dnsKeys.length; i++) {
      const k = dnsKeys[i];
      const v = dnsConst[k];
      if (builtins.dns[k] === undefined) builtins.dns[k] = v;
      if (builtins['node:dns'] && builtins['node:dns'][k] === undefined) builtins['node:dns'][k] = v;
    }
  }

  // ---- Bun.listen / Bun.connect / Bun.udpSocket ----
  if (globalThis.Bun) {
    function wrapBunTcpSocket(netSock, handlers, userData) {
      const wrapper = {
        data: userData,
        get localPort() { return netSock.localPort || 0; },
        get remoteAddress() { return netSock.remoteAddress || ''; },
        get readyState() { return netSock.destroyed ? 0 : (netSock.connecting ? 2 : 1); },
        get authorized() { return Boolean(netSock.authorized); },
        getAuthorizationError() {
          if (netSock.authorized) return null;
          const code = wrapper._bunAuthErrCode || netSock.authorizationError;
          if (!code) return null;
          const err = new Error(String(code));
          err.code = String(code);
          return err;
        },
        setSession(session) {
          if (typeof netSock.setSession === 'function') netSock.setSession(session);
          else netSock._session = session;
        },
        getSession() {
          return typeof netSock.getSession === 'function' ? netSock.getSession() : (netSock._session || null);
        },
        getPeerX509Certificate() {
          if (typeof netSock.getPeerX509Certificate === 'function') return netSock.getPeerX509Certificate();
          return undefined;
        },
        getX509Certificate() {
          if (typeof netSock.getX509Certificate === 'function') return netSock.getX509Certificate();
          if (typeof netSock.getCertificate === 'function') {
            const c = netSock.getCertificate();
            if (c && c.raw) {
              const cr = builtins['node:crypto'] || builtins.crypto;
              if (cr && typeof cr.X509Certificate === 'function') return new cr.X509Certificate(c.raw);
            }
          }
          return undefined;
        },
        [Symbol.dispose]() { this.end(); },
        async [Symbol.asyncDispose]() { this.end(); },
        write(chunk, offset, length) {
          let buf = toBytes(chunk);
          if (typeof offset === 'number') {
            buf = buf.subarray(offset, typeof length === 'number' ? offset + length : undefined);
          }
          netSock.write(buf);
          return buf.byteLength;
        },
        flush() { netSock._flushWrites(); return 0; },
        end(chunk) {
          if (chunk !== undefined) netSock.end(chunk);
          else netSock.end();
        },
        shutdown() { netSock.end(); },
        ref() { netSock.ref(); },
        unref() { netSock.unref(); },
        terminate() { netSock.destroy(); },
        reload(next) { if (next && next.socket) handlers = next.socket; },
      };
      netSock.on('data', (buf) => {
        if (handlers && typeof handlers.data === 'function') handlers.data(wrapper, buf);
      });
      netSock.on('drain', () => {
        if (handlers && typeof handlers.drain === 'function') handlers.drain(wrapper);
      });
      netSock.on('end', () => {
        if (handlers && typeof handlers.end === 'function') handlers.end(wrapper);
        if (!netSock.destroyed && !netSock.writableEnded) {
          try { netSock.end(); } catch {}
        }
      });
      netSock.on('close', () => {
        if (handlers && typeof handlers.close === 'function') handlers.close(wrapper);
      });
      netSock.on('error', (err) => {
        if (handlers && typeof handlers.error === 'function') handlers.error(wrapper, err);
      });
      return wrapper;
    }

    globalThis.Bun.listen = function bunListen(opts) {
      if (!opts || typeof opts !== 'object') throw new TypeError('Bun.listen requires an options object');
      let handlers = opts.socket || {};
      const secure = opts.tls ? builtins.tls[Symbol.for('home.tls.internals')] : undefined;
      const secureOptions = secure && secure.readListener(opts.tls);
      if (typeof opts.unix === 'string' && opts.unix.length > 0 && !opts.unix.startsWith('\0')) {
        const fsMod = builtins['node:fs'] || builtins.fs;
        if (fsMod && typeof fsMod.existsSync === 'function' && fsMod.existsSync(opts.unix)) {
          const e = new Error(`listen EADDRINUSE: address already in use ${opts.unix}`);
          e.code = 'EADDRINUSE';
          e.syscall = 'listen';
          throw e;
        }
      }
      const srv = new NetServer();
      const listenOpts = opts.unix ? { path: opts.unix } : { host: opts.hostname || '0.0.0.0', port: opts.port ?? 0 };
      srv.listen(listenOpts);
      srv.on('connection', (sock) => {
        if (secure) {
          const secureSock = secure.accept(secureOptions, sock);
          const w = wrapBunTcpSocket(secureSock, handlers, opts.data);
          secureSock.once('secure', () => {
            if (typeof handlers.open === 'function') handlers.open(w);
            const failure = secureOptions.requestCert && !secureSock.authorized ? w.getAuthorizationError() : null;
            if (typeof handlers.handshake === 'function') handlers.handshake(w, !failure, failure);
          });
          return;
        }
        const w = wrapBunTcpSocket(sock, handlers, opts.data);
        if (typeof handlers.open === 'function') handlers.open(w);
      });
      const addr = srv.address();
      return {
        get hostname() { return typeof addr === 'object' && addr ? addr.address : (opts.hostname || '0.0.0.0'); },
        get port() { return typeof addr === 'object' && addr ? addr.port : 0; },
        get unix() { return typeof addr === 'string' ? addr : undefined; },
        data: opts.data,
        stop(closeActiveConnections) {
          if (closeActiveConnections) {
            for (const c of srv._connections) c.destroy();
          }
          srv.close();
        },
        ref() { srv.ref(); },
        unref() { srv.unref(); },
        reload(next) { if (next && next.socket) handlers = next.socket; },
        [Symbol.dispose]() { this.stop(true); },
        async [Symbol.asyncDispose]() { this.stop(true); },
      };
    };

    globalThis.Bun.connect = function bunConnect(opts) {
      return new Promise((resolve, reject) => {
        if (!opts || typeof opts !== 'object') { reject(new TypeError('Bun.connect requires an options object')); return; }
        const handlers = opts.socket || {};
        if (opts.tls) {
          const tlsOpts = (typeof opts.tls === 'object' && opts.tls !== null) ? Object.assign({}, opts.tls) : {};
          const hasHandshake = typeof handlers.handshake === 'function';
          const connectOpts = Object.assign({}, tlsOpts, {
            host: opts.hostname || 'localhost',
            port: opts.port,
            rejectUnauthorized: tlsOpts.rejectUnauthorized === true,
          });
          if (tlsOpts.serverName !== undefined && connectOpts.servername === undefined) {
            connectOpts.servername = tlsOpts.serverName;
          }
          if (opts.unix) connectOpts.path = opts.unix;
          const sock = builtins.tls.connect(connectOpts);
          const w = wrapBunTcpSocket(sock, handlers, opts.data);
          let settled = false;
          sock.once('secureConnect', () => {
            settled = true;
            if (typeof handlers.open === 'function') handlers.open(w);
            if (hasHandshake) {
              const authOk = Boolean(sock.authorized);
              let errCode = sock.authorizationError ? String(sock.authorizationError) : 'DEPTH_ZERO_SELF_SIGNED_CERT';
              if (!authOk && errCode === 'ERR_TLS_CERT_ALTNAME_INVALID') {
                errCode = 'HOSTNAME_MISMATCH';
              } else if (!authOk && !tlsOpts.ca && errCode === 'UNABLE_TO_VERIFY_LEAF_SIGNATURE' && typeof sock.getPeerCertificate === 'function') {
                try {
                  const pc = sock.getPeerCertificate();
                  if (pc && pc.subject && pc.issuer && JSON.stringify(pc.subject) === JSON.stringify(pc.issuer)) {
                    errCode = 'DEPTH_ZERO_SELF_SIGNED_CERT';
                  }
                } catch {}
              }
              if (!authOk) w._bunAuthErrCode = errCode;
              const verifyErr = authOk ? null : Object.assign(new Error(errCode), { code: errCode });
              queueMicrotask(() => { if (!sock.destroyed) handlers.handshake(w, authOk, verifyErr); });
            }
            resolve(w);
          });
          sock.once('error', (err) => {
            if (!settled) {
              settled = true;
              const bunErr = new Error('Failed to connect');
              if (err && err.code) bunErr.code = err.code;
              if (err && err.errno !== undefined) bunErr.errno = err.errno;
              if (err && err.syscall) bunErr.syscall = err.syscall;
              if (typeof handlers.connectError === 'function') handlers.connectError(w, bunErr);
              reject(bunErr);
            }
          });
          return;
        }
        const sock = new NetSocket();
        const w = wrapBunTcpSocket(sock, handlers, opts.data);
        let settled = false;
        sock.once('connect', () => {
          settled = true;
          if (typeof handlers.open === 'function') handlers.open(w);
          resolve(w);
        });
        sock.once('error', (err) => {
          if (!settled) {
            settled = true;
            const bunErr = new Error('Failed to connect');
            if (err && err.code) bunErr.code = err.code;
            if (err && err.errno !== undefined) bunErr.errno = err.errno;
            if (err && err.syscall) bunErr.syscall = err.syscall;
            if (typeof handlers.connectError === 'function') handlers.connectError(w, bunErr);
            reject(bunErr);
          }
        });
        if (opts.unix) sock.connect({ path: opts.unix });
        else sock.connect({ host: opts.hostname || 'localhost', port: opts.port });
      });
    };

    globalThis.Bun.udpSocket = function bunUdpSocket(opts = {}) {
      return new Promise((resolve, reject) => {
        const host = opts.hostname || '0.0.0.0';
        const isV6 = host.includes(':');
        const sock = new DgramSocket({ type: isV6 ? 'udp6' : 'udp4', reuseAddr: true });
        let handlers = opts.socket || {};
        const wrapper = {
          get address() { return sock.address(); },
          get port() { return sock.address().port; },
          get hostname() { return sock.address().address; },
          get closed() { return sock._closed; },
          send(data, port, address) {
            const buf = toBytes(data);
            sock.send(buf, port ?? opts.connect?.port, address ?? opts.connect?.hostname);
            return true;
          },
          sendMany(packets) {
            let count = 0;
            for (let i = 0; i < packets.length; i += 3) {
              sock.send(toBytes(packets[i]), packets[i + 1], packets[i + 2]);
              count++;
            }
            return count;
          },
          close() { if (!sock._closed) sock.close(); },
          ref() { sock.ref(); },
          unref() { sock.unref(); },
          reload(next) { if (next && next.socket) handlers = next.socket; },
        };
        sock.on('message', (buf, rinfo) => {
          if (typeof handlers.data === 'function') handlers.data(wrapper, buf, rinfo.port, rinfo.address);
        });
        sock.on('error', (err) => {
          if (typeof handlers.error === 'function') handlers.error(wrapper, err);
        });
        sock.once('listening', () => {
          if (opts.connect) {
            sock.connect(opts.connect.port, opts.connect.hostname, (err) => {
              if (err) reject(err);
              else resolve(wrapper);
            });
          } else {
            resolve(wrapper);
          }
        });
        sock.once('error', (err) => { if (!sock._bound) reject(err); });
        sock.bind(opts.port ?? 0, host);
      });
    };
  }
};
