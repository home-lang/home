// Lazy-loaded node:child_process (ChildProcess, execSync, spawn, execFile, exec, fork).
globalThis.__home_tool_init_cp_ext = function(deps) {
  'use strict';
  const { Buffer, builtins, eventsApi, utilApi, urlApi, childProcess, posixPath, argError, formatReceivedType, ChildProcessProtoTarget } = deps;
  const out = {};
  // ---- node:child_process (ChildProcess, execSync, spawn, exec, execFile, fork) ----
  if (childProcess) {
    const EventEmitterBase = (eventsApi && eventsApi.EventEmitter) || class {
      constructor() { this._ev = new Map(); }
      on(e, fn) { if (!this._ev.has(e)) this._ev.set(e, []); this._ev.get(e).push(fn); return this; }
      once(e, fn) { const w = (...a) => { this.off(e, w); fn(...a); }; return this.on(e, w); }
      off(e, fn) { const a = this._ev.get(e); if (a) { const i = a.indexOf(fn); if (i >= 0) a.splice(i, 1); } return this; }
      emit(e, ...a) { const l = this._ev.get(e); if (!l) return false; for (const fn of l.slice()) fn(...a); return l.length > 0; }
    };
    const CP_SIGNALS = new Set([
      'SIGHUP', 'SIGINT', 'SIGQUIT', 'SIGILL', 'SIGTRAP', 'SIGABRT', 'SIGIOT',
      'SIGBUS', 'SIGFPE', 'SIGKILL', 'SIGUSR1', 'SIGSEGV', 'SIGUSR2', 'SIGPIPE',
      'SIGALRM', 'SIGTERM', 'SIGCHLD', 'SIGCONT', 'SIGSTOP', 'SIGTSTP', 'SIGTTIN',
      'SIGTTOU', 'SIGURG', 'SIGXCPU', 'SIGXFSZ', 'SIGVTALRM', 'SIGPROF', 'SIGWINCH',
      'SIGIO', 'SIGSYS', 'SIGINFO',
    ]);
    function cpReceived(val) {
      if (val === null) return ' Received null';
      if (val === undefined) return ' Received undefined';
      const t = typeof val;
      if (t === 'string') return ` Received type string ('${val}')`;
      if (t === 'number') return ` Received type number (${val})`;
      if (t === 'boolean') return ` Received type boolean (${val})`;
      if (t === 'bigint') return ` Received type bigint (${val}n)`;
      if (t === 'symbol') return ` Received type symbol (${String(val)})`;
      if (t === 'function') return ` Received function ${val.name || ''}`.trimEnd();
      const ctor = val.constructor && val.constructor.name ? val.constructor.name : 'Object';
      return ` Received an instance of ${ctor}`;
    }
    function cpErr(code, msg, Ctor = TypeError) {
      const e = new Ctor(msg);
      e.code = code;
      return e;
    }
    function validateNoNullBytes(val, name) {
      if (typeof val === 'string' && val.includes('\0')) {
        throw cpErr('ERR_INVALID_ARG_VALUE', `The argument '${name}' must be a string without null bytes. Received ${JSON.stringify(val)}`, TypeError);
      }
    }
    function validateCpSignalName(sig) {
      if (sig === undefined || sig === 0) return;
      if (typeof sig === 'number') {
        if (!Number.isInteger(sig) || sig < 0 || sig > 64) {
          throw cpErr('ERR_UNKNOWN_SIGNAL', `Unknown signal: ${sig}`, TypeError);
        }
        return;
      }
      if (typeof sig === 'string') {
        if (!CP_SIGNALS.has(sig.toUpperCase())) {
          throw cpErr('ERR_UNKNOWN_SIGNAL', `Unknown signal: ${sig}`, TypeError);
        }
        return;
      }
      throw cpErr('ERR_INVALID_ARG_TYPE', `The "signal" argument must be of type number or string.${cpReceived(sig)}`, TypeError);
    }
    function validateAbortSignal(sig) {
      if (sig === undefined) return;
      if (sig === null || typeof sig !== 'object' || !('aborted' in sig) || typeof sig.addEventListener !== 'function') {
        throw cpErr('ERR_INVALID_ARG_TYPE', `The "options.signal" property must be an instance of AbortSignal.${cpReceived(sig)}`, TypeError);
      }
    }
    function makeCpAbortError(signal) {
      const cause = (signal && signal.reason !== undefined)
        ? signal.reason
        : (typeof globalThis.DOMException === 'function'
            ? new globalThis.DOMException('The operation was aborted.', 'AbortError')
            : Object.assign(new Error('The operation was aborted.'), { name: 'AbortError', code: 20 }));
      const err = new Error('The operation was aborted');
      err.name = 'AbortError';
      err.code = 'ABORT_ERR';
      err.cause = cause;
      return err;
    }
    function validateCpCommonOpts(opts) {
      if (opts === undefined || opts === null) return;
      if (typeof opts !== 'object') {
        throw cpErr('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${cpReceived(opts)}`, TypeError);
      }
      if (opts.cwd !== undefined && opts.cwd !== null) {
        const cwdStr = (typeof opts.cwd === 'object' && opts.cwd instanceof URL) ? urlApi.fileURLToPath(opts.cwd) : opts.cwd;
        if (typeof cwdStr !== 'string') {
          throw cpErr('ERR_INVALID_ARG_TYPE', `The "options.cwd" property must be of type string or an instance of URL.${cpReceived(opts.cwd)}`, TypeError);
        }
        validateNoNullBytes(cwdStr, 'options.cwd');
      }
      if (opts.shell !== undefined && opts.shell !== false && opts.shell !== true) {
        if (typeof opts.shell !== 'string') {
          throw cpErr('ERR_INVALID_ARG_TYPE', `The "options.shell" property must be of type boolean or string.${cpReceived(opts.shell)}`, TypeError);
        }
        validateNoNullBytes(opts.shell, 'options.shell');
      }
      if (opts.env !== undefined && opts.env !== null) {
        if (typeof opts.env !== 'object') {
          throw cpErr('ERR_INVALID_ARG_TYPE', `The "options.env" property must be of type object.${cpReceived(opts.env)}`, TypeError);
        }
        for (const k of Object.keys(opts.env)) {
          validateNoNullBytes(k, 'options.env');
          if (opts.env[k] !== undefined) validateNoNullBytes(String(opts.env[k]), 'options.env');
        }
      }
      if (opts.timeout !== undefined) {
        if (typeof opts.timeout !== 'number' || !Number.isInteger(opts.timeout) || opts.timeout < 0) {
          throw cpErr('ERR_OUT_OF_RANGE', `The value of "options.timeout" is out of range. Received ${opts.timeout}`, RangeError);
        }
      }
      if (opts.maxBuffer !== undefined) {
        if (typeof opts.maxBuffer !== 'number') {
          throw cpErr('ERR_INVALID_ARG_TYPE', `The "options.maxBuffer" property must be of type number.${cpReceived(opts.maxBuffer)}`, TypeError);
        }
        if (Number.isNaN(opts.maxBuffer) || opts.maxBuffer < 0) {
          throw cpErr('ERR_OUT_OF_RANGE', 'The value of "options.maxBuffer" is out of range.', RangeError);
        }
      }
      if (opts.killSignal !== undefined) validateCpSignalName(opts.killSignal);
      if (opts.uid !== undefined) {
        if (typeof opts.uid !== 'number') {
          throw cpErr('ERR_INVALID_ARG_TYPE', `The "options.uid" property must be of type number.${cpReceived(opts.uid)}`, TypeError);
        }
        if (!Number.isInteger(opts.uid) || opts.uid < -2147483648 || opts.uid > 4294967295) {
          throw cpErr('ERR_OUT_OF_RANGE', 'The value of "options.uid" is out of range.', RangeError);
        }
      }
      if (opts.gid !== undefined) {
        if (typeof opts.gid !== 'number') {
          throw cpErr('ERR_INVALID_ARG_TYPE', `The "options.gid" property must be of type number.${cpReceived(opts.gid)}`, TypeError);
        }
        if (!Number.isInteger(opts.gid) || opts.gid < -2147483648 || opts.gid > 4294967295) {
          throw cpErr('ERR_OUT_OF_RANGE', 'The value of "options.gid" is out of range.', RangeError);
        }
      }
      for (const boolKey of ['detached', 'windowsHide', 'windowsVerbatimArguments']) {
        if (opts[boolKey] !== undefined && typeof opts[boolKey] !== 'boolean') {
          throw cpErr('ERR_INVALID_ARG_TYPE', `The "options.${boolKey}" property must be of type boolean.${cpReceived(opts[boolKey])}`, TypeError);
        }
      }
      if (opts.argv0 !== undefined) {
        if (typeof opts.argv0 !== 'string') {
          throw cpErr('ERR_INVALID_ARG_TYPE', `The "options.argv0" property must be of type string.${cpReceived(opts.argv0)}`, TypeError);
        }
        validateNoNullBytes(opts.argv0, 'options.argv0');
      }
      if (opts.serialization !== undefined && opts.serialization !== 'json' && opts.serialization !== 'advanced') {
        throw cpErr('ERR_INVALID_ARG_VALUE', `The property 'options.serialization' must be 'json' or 'advanced'. Received ${JSON.stringify(opts.serialization)}`, TypeError);
      }
      validateAbortSignal(opts.signal);
    }

    function normalizeCpStdio(stdio) {
      const validStrings = new Set(['pipe', 'overlapped', 'ignore', 'inherit']);
      if (stdio === undefined || stdio === null) return ['pipe', 'pipe', 'pipe'];
      if (typeof stdio === 'string') {
        if (!validStrings.has(stdio)) {
          throw cpErr('ERR_INVALID_ARG_VALUE', `The argument 'stdio' is invalid. Received '${stdio}'`, TypeError);
        }
        return [stdio, stdio, stdio];
      }
      if (!Array.isArray(stdio)) {
        throw cpErr('ERR_INVALID_ARG_TYPE', `The "stdio" argument must be an instance of Array or of type string.${cpReceived(stdio)}`, TypeError);
      }
      const len = Math.max(3, stdio.length);
      const out = new Array(len);
      for (let i = 0; i < len; i++) {
        const s = i < stdio.length ? stdio[i] : undefined;
        if (s === undefined || s === null) {
          out[i] = i < 3 ? 'pipe' : 'ignore';
        } else if (typeof s === 'string') {
          if (s === 'ipc' || validStrings.has(s)) out[i] = s;
          else throw cpErr('ERR_INVALID_ARG_VALUE', `The argument 'stdio[${i}]' is invalid. Received '${s}'`, TypeError);
        } else if (typeof s === 'number') {
          if (!Number.isInteger(s) || s < 0) {
            throw cpErr('ERR_OUT_OF_RANGE', `The value of "stdio[${i}]" is out of range.`, RangeError);
          }
          out[i] = s;
        } else if (typeof s === 'object') {
          out[i] = s;
        } else {
          throw cpErr('ERR_INVALID_ARG_TYPE', `The "stdio[${i}]" argument is invalid.${cpReceived(s)}`, TypeError);
        }
      }
      return out;
    }

    function makeCpReadableStream() {
      const streamMod = builtins && builtins.stream;
      if (streamMod && typeof streamMod.Readable === 'function') {
        const r = new streamMod.Readable({ read() {} });
        return r;
      }
      const s = new EventEmitterBase();
      s._enc = null;
      s.setEncoding = enc => { s._enc = enc; return s; };
      s.resume = () => s;
      s.pause = () => s;
      s.destroy = () => s;
      s.push = (chunk) => {
        if (chunk === null) { s.emit('end'); s.emit('close'); }
        else if (chunk.length > 0) s.emit('data', s._enc ? Buffer.from(chunk).toString(s._enc) : chunk);
        return true;
      };
      return s;
    }

    function makeCpWritableStream(stdinChunks) {
      const streamMod = builtins && builtins.stream;
      if (streamMod && typeof streamMod.Writable === 'function') {
        return new streamMod.Writable({
          write(chunk, enc, cb) {
            if (chunk !== undefined && chunk !== null) {
              stdinChunks.push(Buffer.isBuffer(chunk) ? chunk : Buffer.from(String(chunk), typeof enc === 'string' && enc !== 'buffer' ? enc : 'utf8'));
            }
            cb();
          },
        });
      }
      return {
        write(chunk, enc) {
          if (chunk !== undefined && chunk !== null) {
            stdinChunks.push(Buffer.isBuffer(chunk) ? chunk : Buffer.from(String(chunk), typeof enc === 'string' ? enc : 'utf8'));
          }
          return true;
        },
        end(chunk, enc, cb) {
          if (typeof chunk === 'function') { cb = chunk; chunk = undefined; }
          else if (typeof enc === 'function') { cb = enc; enc = undefined; }
          if (chunk !== undefined && chunk !== null) this.write(chunk, enc);
          if (typeof cb === 'function') queueMicrotask(cb);
          return this;
        },
        destroy() {},
      };
    }

    class ChildProcess extends EventEmitterBase {
      constructor() {
        super();
        this._stdin = null;
        this._stdout = null;
        this._stderr = null;
        this.stdio = [null, null, null];
        this.pid = undefined;
        this.connected = false;
        this.exitCode = null;
        this.signalCode = null;
        this.killed = false;
        this.spawnargs = [];
        this.spawnfile = '';
        this._aborted = false;
      }
      get stdin() { return this._stdin; }
      set stdin(v) { this._stdin = v; this.stdio[0] = v; }
      get stdout() { return this._stdout; }
      set stdout(v) { this._stdout = v; this.stdio[1] = v; }
      get stderr() { return this._stderr; }
      set stderr(v) { this._stderr = v; this.stdio[2] = v; }
      spawn(options) {
        if (options === null || typeof options !== 'object') {
          throw cpErr('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${cpReceived(options)}`, TypeError);
        }
        if (options.envPairs !== undefined && !Array.isArray(options.envPairs)) {
          throw cpErr('ERR_INVALID_ARG_TYPE', `The "options.envPairs" property must be of type Array.${cpReceived(options.envPairs)}`, TypeError);
        }
        if (options.args !== undefined && !Array.isArray(options.args)) {
          throw cpErr('ERR_INVALID_ARG_TYPE', `The "options.args" property must be of type Array.${cpReceived(options.args)}`, TypeError);
        }
        if (typeof options.file !== 'string') {
          throw cpErr('ERR_INVALID_ARG_TYPE', `The "options.file" property must be of type string.${cpReceived(options.file)}`, TypeError);
        }
        validateNoNullBytes(options.file, 'options.file');
        const args = options.args ? options.args.map((a, i) => {
          const s = String(a);
          validateNoNullBytes(s, `options.args[${i}]`);
          return s;
        }) : [];
        const stdioNorm = normalizeCpStdio(options.stdio);
        this.spawnfile = options.file;
        this.spawnargs = args.length > 0 && args[0] === options.file ? args.slice() : [options.file, ...args];
        this.pid = (globalThis.process && typeof globalThis.process.pid === 'number' ? globalThis.process.pid : 1000) + Math.floor(Math.random() * 10000) + 1;
        this.stdio = new Array(stdioNorm.length).fill(null);
        const stdinChunks = [];
        if (stdioNorm[0] === 'pipe' || stdioNorm[0] === 'overlapped') this.stdin = makeCpWritableStream(stdinChunks);
        if (stdioNorm[1] === 'pipe' || stdioNorm[1] === 'overlapped') this.stdout = makeCpReadableStream();
        if (stdioNorm[2] === 'pipe' || stdioNorm[2] === 'overlapped') this.stderr = makeCpReadableStream();
        return this;
      }
      kill(signal) {
        if (signal !== undefined) validateCpSignalName(signal);
        if (this.exitCode !== null || this.signalCode !== null) return false;
        if (signal !== 0 && signal !== '0') this.killed = true;
        return true;
      }
      ref() { return this; }
      unref() { return this; }
      disconnect() { this.connected = false; }
      [Symbol.dispose]() {
        if (this.exitCode === null && this.signalCode === null && !this.killed) {
          try { this.kill(); } catch {}
        }
      }
      [Symbol.dispose]() {
        if (!this.killed && this.exitCode === null && this.signalCode === null) {
          try { this.kill(); } catch {}
        }
      }
      send(_msg, sendHandle, options, callback) {
        const cb = typeof sendHandle === 'function' ? sendHandle
          : (typeof options === 'function' ? options : (typeof callback === 'function' ? callback : null));
        const err = cpErr('ERR_IPC_CHANNEL_CLOSED', 'Channel closed', Error);
        const sched = (globalThis.process && typeof globalThis.process.nextTick === 'function') ? globalThis.process.nextTick : queueMicrotask;
        if (cb) { sched(() => cb(err)); return false; }
        sched(() => this.emit('error', err));
        return false;
      }
    }
    out.ChildProcess = ChildProcess;
    {
      out.execSync = function execSync(command, options) {
        if (typeof command !== 'string') throw cpErr('ERR_INVALID_ARG_TYPE', `The "command" argument must be of type string.${cpReceived(command)}`, TypeError);
        validateNoNullBytes(command, 'command');
        validateCpCommonOpts(options);
        const opts = Object.assign({}, options || {});
        const shell = typeof opts.shell === 'string' ? opts.shell : '/bin/sh';
        const res = childProcess.spawnSync(shell, ['-c', String(command)], opts);
        if (res.error) throw res.error;
        if (res.status !== 0) {
          const err = new Error(`Command failed: ${command}`);
          err.status = res.status;
          err.signal = res.signal;
          err.stdout = res.stdout;
          err.stderr = res.stderr;
          err.output = res.output;
          throw err;
        }
        return res.stdout !== undefined && res.stdout !== null ? res.stdout : Buffer.alloc(0);
      };
    }
    {
      out.spawn = function spawn(command, argsOrOpts, maybeOpts) {
        if (typeof command !== 'string') {
          throw cpErr('ERR_INVALID_ARG_TYPE', `The "file" argument must be of type string.${cpReceived(command)}`, TypeError);
        }
        if (command.length === 0) {
          throw cpErr('ERR_INVALID_ARG_VALUE', `The argument 'file' cannot be empty. Received ''`, TypeError);
        }
        validateNoNullBytes(command, 'file');
        let args = [];
        let opts = {};
        if (Array.isArray(argsOrOpts)) {
          args = argsOrOpts.map((a, i) => {
            const s = String(a);
            validateNoNullBytes(s, `args[${i}]`);
            return s;
          });
          opts = maybeOpts || {};
        } else if (argsOrOpts !== undefined && argsOrOpts !== null) {
          if (typeof argsOrOpts !== 'object') {
            throw cpErr('ERR_INVALID_ARG_TYPE', `The "args" argument must be an instance of Array.${cpReceived(argsOrOpts)}`, TypeError);
          }
          opts = argsOrOpts;
        }
        validateCpCommonOpts(opts);
        const stdioNorm = normalizeCpStdio(opts.stdio);
        const cp = new ChildProcess();
        cp.spawnfile = String(command);
        cp.spawnargs = [opts.argv0 !== undefined ? String(opts.argv0) : String(command), ...args];
        cp.stdio = new Array(stdioNorm.length).fill(null);
        const stdinChunks = [];
        if (stdioNorm[0] === 'pipe' || stdioNorm[0] === 'overlapped') cp.stdin = makeCpWritableStream(stdinChunks);
        if (stdioNorm[1] === 'pipe' || stdioNorm[1] === 'overlapped') cp.stdout = makeCpReadableStream();
        if (stdioNorm[2] === 'pipe' || stdioNorm[2] === 'overlapped') cp.stderr = makeCpReadableStream();
        for (let i = 3; i < stdioNorm.length; i++) {
          if (stdioNorm[i] === 'pipe' || stdioNorm[i] === 'overlapped') cp.stdio[i] = makeCpReadableStream();
        }
        const resolvedCwd = (opts.cwd !== undefined && opts.cwd !== null && opts.cwd !== '')
          ? ((typeof opts.cwd === 'object' && opts.cwd instanceof URL) ? urlApi.fileURLToPath(opts.cwd) : String(opts.cwd))
          : undefined;
        const fsMod = builtins && builtins.fs;
        if (resolvedCwd !== undefined && fsMod && typeof fsMod.existsSync === 'function' && !fsMod.existsSync(resolvedCwd)) {
          cp.pid = undefined;
          queueMicrotask(() => {
            const err = new Error(`spawn ${command} ENOENT`);
            err.errno = -2;
            err.code = 'ENOENT';
            err.syscall = `spawn ${command}`;
            err.path = command;
            err.spawnargs = args;
            cp.exitCode = -1;
            cp.emit('error', err);
            cp.emit('exit', -1, null);
            cp.emit('close', -1, null);
          });
          return cp;
        }
        cp.pid = (globalThis.process && typeof globalThis.process.pid === 'number' ? globalThis.process.pid : 1000) + Math.floor(Math.random() * 10000) + 1;
        const signal = opts.signal;
        if (signal && signal.aborted) {
          cp._aborted = true;
          cp.killed = true;
          queueMicrotask(() => {
            cp.emit('error', makeCpAbortError(signal));
            cp.emit('close', null, opts.killSignal || 'SIGTERM');
          });
          return cp;
        }
        let onAbort = null;
        if (signal) {
          onAbort = () => {
            if (cp._aborted || cp.exitCode !== null) return;
            cp._aborted = true;
            cp.killed = true;
            cp.emit('error', makeCpAbortError(signal));
            cp.emit('close', null, opts.killSignal || 'SIGTERM');
          };
          signal.addEventListener('abort', onAbort, { once: true });
        }
        queueMicrotask(() => {
          if (cp._aborted) return;
          try {
            const spawnCmd = opts.shell ? (typeof opts.shell === 'string' ? opts.shell : '/bin/sh') : String(command);
            const spawnArgs = opts.shell ? ['-c', [command, ...args].join(' ')] : args.slice();
            const syncOpts = {
              stdio: 'pipe',
              env: opts.env !== undefined ? opts.env : Object.assign({}, globalThis.process ? globalThis.process.env : {}),
              maxBuffer: opts._captureMaxBuffer !== undefined ? opts._captureMaxBuffer : (32 * 1024 * 1024),
            };
            if (resolvedCwd !== undefined) {
              syncOpts.cwd = resolvedCwd;
            }
            if (opts.timeout !== undefined && opts.timeout > 0) syncOpts.timeout = opts.timeout;
            if (opts.killSignal !== undefined) syncOpts.killSignal = opts.killSignal;
            else if (opts.timeout !== undefined && opts.timeout > 0) syncOpts.killSignal = 'SIGTERM';
            if (opts.input !== undefined) syncOpts.input = opts.input;
            else if (stdinChunks.length > 0) syncOpts.input = Buffer.concat(stdinChunks);
            const res = childProcess.spawnSync(spawnCmd, spawnArgs, syncOpts);
            if (signal && onAbort) { try { signal.removeEventListener('abort', onAbort); } catch {} }
            if (cp._aborted) return;
            if (res.pid) cp.pid = res.pid;
            cp.exitCode = res.status;
            cp.signalCode = res.signal;
            if (res.error) {
              if (res.error.code === 'ETIMEDOUT') {
                cp.killed = true;
                const sig = res.signal || opts.killSignal || 'SIGTERM';
                cp.signalCode = sig;
                cp.exitCode = null;
                if (cp.stdout) {
                  if (res.stdout && res.stdout.length > 0) cp.stdout.push(res.stdout);
                  cp.stdout.push(null);
                }
                if (cp.stderr) {
                  if (res.stderr && res.stderr.length > 0) cp.stderr.push(res.stderr);
                  cp.stderr.push(null);
                }
                cp.emit('exit', null, sig);
                cp.emit('close', null, sig);
                return;
              }
              cp.pid = undefined;
              cp.exitCode = -1;
              cp.emit('error', res.error);
              cp.emit('close', -1, null);
              return;
            }
            cp.emit('spawn');
            if (cp.stdout) {
              if (res.stdout && res.stdout.length > 0) cp.stdout.push(res.stdout);
              cp.stdout.push(null);
            } else if (res.stdout && res.stdout.length > 0 && fsMod && typeof fsMod.writeSync === 'function') {
              const outFd = typeof stdioNorm[1] === 'number'
                ? stdioNorm[1]
                : (stdioNorm[1] && typeof stdioNorm[1] === 'object' && typeof stdioNorm[1].fd === 'number' ? stdioNorm[1].fd : -1);
              if (outFd >= 0) {
                try { fsMod.writeSync(outFd, res.stdout); } catch {}
              } else if (stdioNorm[1] === 'inherit' && globalThis.process && globalThis.process.stdout && typeof globalThis.process.stdout.write === 'function') {
                try { globalThis.process.stdout.write(res.stdout); } catch {}
              }
            }
            if (cp.stderr) {
              if (res.stderr && res.stderr.length > 0) cp.stderr.push(res.stderr);
              cp.stderr.push(null);
            } else if (res.stderr && res.stderr.length > 0 && fsMod && typeof fsMod.writeSync === 'function') {
              const errFd = typeof stdioNorm[2] === 'number'
                ? stdioNorm[2]
                : (stdioNorm[2] && typeof stdioNorm[2] === 'object' && typeof stdioNorm[2].fd === 'number' ? stdioNorm[2].fd : -1);
              if (errFd >= 0) {
                try { fsMod.writeSync(errFd, res.stderr); } catch {}
              } else if (stdioNorm[2] === 'inherit' && globalThis.process && globalThis.process.stderr && typeof globalThis.process.stderr.write === 'function') {
                try { globalThis.process.stderr.write(res.stderr); } catch {}
              }
            }
            cp.emit('exit', res.status, res.signal);
            cp.emit('close', res.status, res.signal);
          } catch (err) {
            if (signal && onAbort) { try { signal.removeEventListener('abort', onAbort); } catch {} }
            cp.emit('error', err);
          }
        });
        return cp;
      };
    }
    {
      out.execFile = function execFile(file, argsOrOptsOrCb, optsOrCb, maybeCb) {
        let args = [], opts = {}, cb = null;
        if (typeof argsOrOptsOrCb === 'function') cb = argsOrOptsOrCb;
        else if (Array.isArray(argsOrOptsOrCb)) {
          args = argsOrOptsOrCb;
          if (typeof optsOrCb === 'function') cb = optsOrCb;
          else { opts = optsOrCb || {}; cb = maybeCb; }
        } else {
          opts = argsOrOptsOrCb || {};
          cb = typeof optsOrCb === 'function' ? optsOrCb : maybeCb;
        }
        validateCpCommonOpts(opts);
        if (opts.maxBuffer !== undefined) {
          if (typeof opts.maxBuffer !== 'number') {
            throw cpErr('ERR_INVALID_ARG_TYPE', `The "options.maxBuffer" property must be of type number.${cpReceived(opts.maxBuffer)}`, TypeError);
          }
          if (Number.isNaN(opts.maxBuffer) || opts.maxBuffer < 0) {
            throw cpErr('ERR_OUT_OF_RANGE', `The value of "options.maxBuffer" is out of range. It must be >= 0. Received ${opts.maxBuffer}`, RangeError);
          }
        }
        if (opts.timeout !== undefined) {
          if (typeof opts.timeout !== 'number') {
            throw cpErr('ERR_INVALID_ARG_TYPE', `The "options.timeout" property must be of type number.${cpReceived(opts.timeout)}`, TypeError);
          }
          if (!Number.isInteger(opts.timeout) || opts.timeout < 0) {
            throw cpErr('ERR_OUT_OF_RANGE', `The value of "options.timeout" is out of range. It must be >= 0. Received ${opts.timeout}`, RangeError);
          }
        }
        const maxBuffer = opts.maxBuffer !== undefined ? opts.maxBuffer : 1024 * 1024;
        const killSignal = opts.killSignal !== undefined ? opts.killSignal : 'SIGTERM';
        const displayCmd = opts._execCommand || file;
        const spawnOpts = Object.assign({}, opts, {
          _captureMaxBuffer: Math.min(32 * 1024 * 1024, Number.isFinite(maxBuffer) ? Math.max(maxBuffer + 65536, 1024 * 1024) : 32 * 1024 * 1024),
        });
        const cp = childProcess.spawn(file, args, spawnOpts);
        const outChunks = [], errChunks = [];
        let outBytes = 0;
        let errBytes = 0;
        let killedByTimeout = false;
        let timeoutId = null;
        let settled = false;
        const clearTimersAndSignals = () => {
          if (timeoutId !== null) { clearTimeout(timeoutId); timeoutId = null; }
          if (opts.signal && onAbort && typeof opts.signal.removeEventListener === 'function') {
            opts.signal.removeEventListener('abort', onAbort);
          }
        };
        const makeExecAbortErr = (sig) => {
          const e = new Error('The operation was aborted');
          e.name = 'AbortError';
          e.code = 'ABORT_ERR';
          if (sig && sig.reason !== undefined) e.cause = sig.reason;
          return e;
        };
        const onAbort = opts.signal ? () => {
          if (settled) return;
          settled = true;
          clearTimersAndSignals();
          try { cp.kill(killSignal); } catch {}
          if (typeof cb === 'function') cb(makeExecAbortErr(opts.signal), '', '');
        } : null;
        if (opts.signal) {
          if (opts.signal.aborted) {
            queueMicrotask(onAbort);
          } else if (typeof opts.signal.addEventListener === 'function') {
            opts.signal.addEventListener('abort', onAbort, { once: true });
          }
        }
        if (typeof opts.timeout === 'number' && opts.timeout > 0) {
          timeoutId = setTimeout(() => {
            timeoutId = null;
            if (settled) return;
            killedByTimeout = true;
            try { cp.kill(killSignal); } catch {}
          }, opts.timeout);
          if (timeoutId && typeof timeoutId.unref === 'function') timeoutId.unref();
        }
        const hasExplicitEncOpt = Object.prototype.hasOwnProperty.call(opts, 'encoding');
        const rawStreamEnc = hasExplicitEncOpt ? opts.encoding : 'utf8';
        const streamEnc = (typeof rawStreamEnc === 'string' && rawStreamEnc !== 'buffer' && Buffer.isEncoding(rawStreamEnc)) ? rawStreamEnc : null;
        if (streamEnc) {
          if (cp.stdout && typeof cp.stdout.setEncoding === 'function') cp.stdout.setEncoding(streamEnc);
          if (cp.stderr && typeof cp.stderr.setEncoding === 'function') cp.stderr.setEncoding(streamEnc);
        }
        if (cp.stdout) cp.stdout.on('data', c => {
          const b = Buffer.isBuffer(c) ? c : Buffer.from(c, streamEnc || 'utf8');
          outChunks.push(b);
          outBytes += b.byteLength;
          if (outBytes > maxBuffer) { try { cp.kill(killSignal); } catch {} }
        });
        if (cp.stderr) cp.stderr.on('data', c => {
          const b = Buffer.isBuffer(c) ? c : Buffer.from(c, streamEnc || 'utf8');
          errChunks.push(b);
          errBytes += b.byteLength;
          if (errBytes > maxBuffer) { try { cp.kill(killSignal); } catch {} }
        });
        cp.on('error', err => {
          if (settled) return;
          settled = true;
          clearTimersAndSignals();
          if (err.stdout === undefined) err.stdout = '';
          if (err.stderr === undefined) err.stderr = '';
          if (typeof cb === 'function') cb(err, '', '');
        });
        cp.on('close', (code, signal) => {
          if (settled) return;
          settled = true;
          clearTimersAndSignals();
          const hasExplicitEnc = Object.prototype.hasOwnProperty.call(opts, 'encoding');
          const rawEnc = hasExplicitEnc ? opts.encoding : 'utf8';
          const enc = (typeof rawEnc === 'string' && rawEnc !== 'buffer' && Buffer.isEncoding(rawEnc)) ? rawEnc : null;
          const isBufEnc = enc === null;
          const stdoutBuf = Buffer.concat(outChunks);
          const stderrBuf = Buffer.concat(errChunks);
          let stdout = enc ? stdoutBuf.toString(enc) : stdoutBuf;
          let stderr = enc ? stderrBuf.toString(enc) : stderrBuf;
          if (typeof cb === 'function') {
            if (stdoutBuf.byteLength > maxBuffer) {
              const truncOut = isBufEnc ? stdoutBuf.subarray(0, maxBuffer) : stdout.slice(0, maxBuffer);
              const err = new RangeError('stdout maxBuffer length exceeded');
              err.code = 'ERR_CHILD_PROCESS_STDIO_MAXBUFFER';
              err.stdout = truncOut;
              err.stderr = stderr;
              cb(err, truncOut, stderr);
              return;
            }
            if (stderrBuf.byteLength > maxBuffer) {
              const truncErr = isBufEnc ? stderrBuf.subarray(0, maxBuffer) : stderr.slice(0, maxBuffer);
              const err = new RangeError('stderr maxBuffer length exceeded');
              err.code = 'ERR_CHILD_PROCESS_STDIO_MAXBUFFER';
              err.stdout = stdout;
              err.stderr = truncErr;
              cb(err, stdout, truncErr);
              return;
            }
            if (code !== 0 || signal || killedByTimeout) {
              const err = new Error(`Command failed: ${displayCmd}${stderr ? '\n' + stderr : ''}`);
              err.killed = Boolean(cp.killed || signal || killedByTimeout);
              err.code = (signal || killedByTimeout) ? null : code;
              err.signal = signal || (killedByTimeout ? killSignal : null);
              err.cmd = displayCmd;
              err.stdout = stdout;
              err.stderr = stderr;
              cb(err, stdout, stderr);
            } else {
              cb(null, stdout, stderr);
            }
          }
        });
        return cp;
      };
      out.execFilePromisified = function execFilePromisified(file, argsOrOpts, maybeOpts) {
        const checkOpts = Array.isArray(argsOrOpts) ? maybeOpts : argsOrOpts;
        validateCpCommonOpts(checkOpts);
        let child;
        const p = new Promise((resolve, reject) => {
          const cb = (err, stdout, stderr) => {
            if (err) {
              if (err.stdout === undefined) err.stdout = stdout ?? '';
              if (err.stderr === undefined) err.stderr = stderr ?? '';
              reject(err);
            } else resolve({ stdout: stdout ?? '', stderr: stderr ?? '' });
          };
          if (Array.isArray(argsOrOpts)) child = childProcess.execFile(file, argsOrOpts, maybeOpts || {}, cb);
          else child = childProcess.execFile(file, argsOrOpts || {}, cb);
        });
        p.child = child;
        return p;
      };
    }
    {
      out.exec = function exec(command, optsOrCb, maybeCb) {
        if (typeof command !== 'string') {
          throw cpErr('ERR_INVALID_ARG_TYPE', `The "command" argument must be of type string.${cpReceived(command)}`, TypeError);
        }
        validateNoNullBytes(command, 'command');
        const opts = typeof optsOrCb === 'function' ? {} : Object.assign({}, optsOrCb || {});
        const cb = typeof optsOrCb === 'function' ? optsOrCb : maybeCb;
        validateCpCommonOpts(opts);
        const shell = typeof opts.shell === 'string' ? opts.shell : '/bin/sh';
        opts._execCommand = String(command);
        return childProcess.execFile(shell, ['-c', String(command)], opts, cb);
      };
      out.execPromisified = function execPromisified(command, opts) {
        if (typeof command !== 'string') {
          throw cpErr('ERR_INVALID_ARG_TYPE', `The "command" argument must be of type string.${cpReceived(command)}`, TypeError);
        }
        validateNoNullBytes(command, 'command');
        validateCpCommonOpts(opts);
        let child;
        const p = new Promise((resolve, reject) => {
          child = childProcess.exec(command, opts || {}, (err, stdout, stderr) => {
            if (err) {
              if (err.stdout === undefined) err.stdout = stdout ?? '';
              if (err.stderr === undefined) err.stderr = stderr ?? '';
              reject(err);
            } else resolve({ stdout: stdout ?? '', stderr: stderr ?? '' });
          });
        });
        p.child = child;
        return p;
      };
    }
    {
      let forkSeq = 0;
      out.fork = function fork(modulePath, args, opts) {
        const modStr = (typeof modulePath === 'object' && modulePath instanceof URL)
          ? urlApi.fileURLToPath(modulePath)
          : (Buffer.isBuffer(modulePath) ? modulePath.toString('utf8') : modulePath);
        if (typeof modStr !== 'string') {
          throw cpErr('ERR_INVALID_ARG_TYPE', `The "modulePath" argument must be of type string, Buffer, or URL.${cpReceived(modulePath)}`, TypeError);
        }
        validateNoNullBytes(modStr, 'modulePath');
        let rawArgs = args;
        let rawOpts = opts;
        if (rawArgs === null || rawArgs === undefined) {
          rawArgs = [];
        } else if (Array.isArray(rawArgs)) {
          // args array provided, third arg is opts
        } else if (typeof rawArgs === 'object') {
          rawOpts = rawArgs;
          rawArgs = [];
        } else {
          throw cpErr('ERR_INVALID_ARG_TYPE', `The "args" argument must be an instance of Array.${cpReceived(rawArgs)}`, TypeError);
        }
        if (rawOpts !== undefined && rawOpts !== null && (typeof rawOpts !== 'object' || Array.isArray(rawOpts))) {
          throw cpErr('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${cpReceived(rawOpts)}`, TypeError);
        }
        const a = rawArgs.map((v, i) => {
          const s = String(v);
          validateNoNullBytes(s, `args[${i}]`);
          return s;
        });
        const o = Object.assign({}, rawOpts || {});
        validateCpCommonOpts(o);
        if (o.execPath !== undefined) {
          if (typeof o.execPath !== 'string') throw cpErr('ERR_INVALID_ARG_TYPE', `The "options.execPath" property must be of type string.${cpReceived(o.execPath)}`, TypeError);
          validateNoNullBytes(o.execPath, 'options.execPath');
        }
        if (o.execArgv !== undefined && !Array.isArray(o.execArgv)) {
          throw cpErr('ERR_INVALID_ARG_TYPE', `The "options.execArgv" property must be of type Array.${cpReceived(o.execArgv)}`, TypeError);
        }
        if (o.silent !== undefined && typeof o.silent !== 'boolean') {
          throw cpErr('ERR_INVALID_ARG_TYPE', `The "options.silent" property must be of type boolean.${cpReceived(o.silent)}`, TypeError);
        }
        if (o.stdio === undefined) {
          o.stdio = o.silent ? ['pipe', 'pipe', 'pipe', 'ipc'] : ['inherit', 'inherit', 'inherit', 'ipc'];
        } else if (typeof o.stdio === 'string') {
          if (o.stdio !== 'pipe' && o.stdio !== 'inherit' && o.stdio !== 'ignore' && o.stdio !== 'overlapped') {
            throw cpErr('ERR_INVALID_ARG_VALUE', `The argument 'stdio' is invalid. Received '${o.stdio}'`, TypeError);
          }
          o.stdio = [o.stdio, o.stdio, o.stdio, 'ipc'];
        } else if (Array.isArray(o.stdio) && !o.stdio.includes('ipc')) {
          throw cpErr('ERR_CHILD_PROCESS_IPC_REQUIRED', 'Forked processes must have an IPC channel');
        }
        const execArgv = Array.isArray(o.execArgv) ? o.execArgv.map((v, i) => {
          const s = String(v);
          validateNoNullBytes(s, `options.execArgv[${i}]`);
          return s;
        }) : (Array.isArray(globalThis.process && globalThis.process.execArgv) ? globalThis.process.execArgv.slice() : []);
        const netMod = builtins['node:net'] || builtins.net;
        const osMod = builtins['node:os'] || builtins.os;
        const fsMod = builtins['node:fs'] || builtins.fs;
        const pathMod = builtins['node:path'] || builtins.path;
        let ipcServer = null;
        let ipcSocket = null;
        let ipcSockPath = null;
        const pendingOut = [];
        let forkPendingMsgs = 0;
        let ipcConnected = false;
        let recvBuf = '';

        let child = null;
        const cleanupSock = () => {
          if (ipcSocket) { try { ipcSocket.destroy(); } catch {} ipcSocket = null; }
          if (ipcServer) { try { ipcServer.close(); } catch {} ipcServer = null; }
          if (ipcSockPath) { try { if (fsMod) fsMod.unlinkSync(ipcSockPath); } catch {} ipcSockPath = null; }
        };
        const useAdvForkIpc = o.serialization === 'advanced';
        if (netMod && typeof netMod.createServer === 'function' && osMod && pathMod) {
          ipcSockPath = pathMod.join(osMod.tmpdir(), `home-ipc-${process.pid}-${Date.now()}-${++forkSeq}.sock`);
          try { if (fsMod) fsMod.unlinkSync(ipcSockPath); } catch {}
          ipcConnected = true;
          const forkIpcEnv = { HOME_IPC_SOCKET: ipcSockPath };
          if (useAdvForkIpc) forkIpcEnv.HOME_IPC_SERIALIZATION = 'advanced';
          o.env = Object.assign({}, o.env || process.env, forkIpcEnv);
          ipcServer = netMod.createServer((sock) => {
            ipcSocket = sock;
            sock.on('error', () => {});
            while (pendingOut.length > 0) {
              const item = pendingOut.shift();
              try { sock.write(item.payload, item.cb); } catch (err) { if (item.cb) item.cb(err); }
            }
            const recvChunks = [];
            let forkAdvNeed = -1;
            let forkAdvAvail = 0;
            const consumeForkAdv = (n) => {
              if (n === 0) return Buffer.alloc(0);
              if (recvChunks.length === 1 && recvChunks[0].byteLength === n) {
                forkAdvAvail -= n;
                return recvChunks.pop();
              }
              const out = Buffer.allocUnsafe(n);
              let off = 0;
              while (off < n) {
                const head = recvChunks[0];
                const take = Math.min(n - off, head.byteLength);
                head.copy(out, off, 0, take);
                off += take;
                if (take === head.byteLength) recvChunks.shift();
                else recvChunks[0] = head.subarray(take);
              }
              forkAdvAvail -= n;
              return out;
            };
            sock.on('data', (chunk) => {
              const b = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
              if (useAdvForkIpc) {
                if (b.byteLength === 0) return;
                recvChunks.push(b);
                forkAdvAvail += b.byteLength;
                const v8Mod = builtins['node:v8'] || builtins.v8;
                while (true) {
                  if (forkAdvNeed === -1) {
                    if (forkAdvAvail < 4) break;
                    const hdr = consumeForkAdv(4);
                    forkAdvNeed = hdr.readUInt32BE(0);
                  }
                  if (forkAdvAvail < forkAdvNeed) break;
                  const msgBuf = consumeForkAdv(forkAdvNeed);
                  forkAdvNeed = -1;
                  let parsed;
                  try {
                    parsed = v8Mod && typeof v8Mod.deserialize === 'function'
                      ? v8Mod.deserialize(msgBuf)
                      : JSON.parse(msgBuf.toString('utf8'));
                  } catch { continue; }
                  const msgToEmit = parsed;
                  const schedForkIpc = (globalThis.process && typeof globalThis.process.nextTick === 'function')
                    ? globalThis.process.nextTick
                    : queueMicrotask;
                  forkPendingMsgs++;
                  schedForkIpc(() => { forkPendingMsgs--; if (child) child.emit('message', msgToEmit); });
                }
                return;
              }
              let pos = 0;
              let nl;
              while ((nl = b.indexOf(0x0a, pos)) !== -1) {
                let lineBuf;
                if (recvChunks.length === 0) {
                  lineBuf = b.subarray(pos, nl);
                } else {
                  if (nl > pos) recvChunks.push(b.subarray(pos, nl));
                  lineBuf = Buffer.concat(recvChunks);
                  recvChunks.length = 0;
                }
                pos = nl + 1;
                if (lineBuf.length === 0) continue;
                let parsed;
                try {
                  parsed = JSON.parse(lineBuf.toString('utf8'));
                } catch { continue; }
                const msgToEmit = parsed;
                const schedForkIpc = (globalThis.process && typeof globalThis.process.nextTick === 'function')
                  ? globalThis.process.nextTick
                  : queueMicrotask;
                forkPendingMsgs++;
                schedForkIpc(() => { forkPendingMsgs--; if (child) child.emit('message', msgToEmit); });
              }
              if (pos < b.length) recvChunks.push(pos === 0 ? b : b.subarray(pos));
            });
            sock.on('close', () => {
              if (ipcConnected) {
                ipcConnected = false;
                const schedClose = (globalThis.process && typeof globalThis.process.nextTick === 'function')
                  ? globalThis.process.nextTick
                  : queueMicrotask;
                schedClose(() => { if (child) child.emit('disconnect'); });
              }
              cleanupSock();
            });
          });
          ipcServer.listen(ipcSockPath);
        }

        const execPath = o.execPath || globalThis.process.execPath;
        o.shell = false;
        child = childProcess.spawn(execPath, [...execArgv, modStr, ...a], o);

        if (ipcSockPath && netMod && typeof child.send !== 'function') {
          child._homeIpcState = {
            get socket() { return ipcSocket; },
            get pending() { return forkPendingMsgs; },
          };
          child.on('exit', () => {
            ipcConnected = false;
            cleanupSock();
          });
          const channelObj = {
            ref() { if (ipcSocket && typeof ipcSocket.ref === 'function') ipcSocket.ref(); },
            unref() { if (ipcSocket && typeof ipcSocket.unref === 'function') ipcSocket.unref(); },
          };
          Object.defineProperty(child, 'channel', {
            get() { return ipcConnected ? channelObj : null; },
            enumerable: true,
            configurable: true,
          });
          Object.defineProperty(child, 'connected', {
            get() { return ipcConnected; },
            enumerable: true,
            configurable: true,
          });
          child.send = function send(message, sendHandle, options, callback) {
            if (message === undefined) {
              throw cpErr('ERR_MISSING_ARGS', 'The "message" argument must be specified', TypeError);
            }
            if (typeof message === 'symbol' || typeof message === 'function' || (!useAdvForkIpc && typeof message === 'bigint')) {
              throw cpErr('ERR_INVALID_ARG_TYPE', `The "message" argument must be one of type string, object, number, or boolean.${cpReceived(message)}`, TypeError);
            }
            const cb = typeof sendHandle === 'function' ? sendHandle
              : (typeof options === 'function' ? options : (typeof callback === 'function' ? callback : null));
            if (typeof sendHandle !== 'function' && typeof options !== 'function' && options !== undefined) {
              if (options === null || typeof options !== 'object') {
                throw cpErr('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${cpReceived(options)}`, TypeError);
              }
              if (options.keepOpen !== undefined && typeof options.keepOpen !== 'boolean') {
                throw cpErr('ERR_INVALID_ARG_TYPE', `The "options.keepOpen" property must be of type boolean.${cpReceived(options.keepOpen)}`, TypeError);
              }
            }
            if (!ipcConnected) {
              const err = cpErr('ERR_IPC_CHANNEL_CLOSED', 'Channel closed', Error);
              const sched = (globalThis.process && typeof globalThis.process.nextTick === 'function') ? globalThis.process.nextTick : queueMicrotask;
              if (cb) { sched(() => cb(err)); return false; }
              sched(() => child.emit('error', err));
              return false;
            }
            let payload;
            if (useAdvForkIpc) {
              const v8Mod = builtins['node:v8'] || builtins.v8;
              const rawSer = v8Mod && typeof v8Mod.serialize === 'function'
                ? v8Mod.serialize(message)
                : Buffer.from(JSON.stringify(message), 'utf8');
              const serBuf = Buffer.isBuffer(rawSer) ? rawSer : Buffer.from(rawSer.buffer, rawSer.byteOffset, rawSer.byteLength);
              const frame = Buffer.allocUnsafe(4 + serBuf.byteLength);
              frame.writeUInt32BE(serBuf.byteLength, 0);
              serBuf.copy(frame, 4);
              payload = frame;
            } else {
              payload = JSON.stringify(message) + '\n';
            }
            if (ipcSocket) {
              try { ipcSocket.write(payload, cb || undefined); } catch (err) { if (cb) cb(err); return false; }
            } else {
              pendingOut.push({ payload, cb });
            }
            return true;
          };
          const origChildUnref = typeof child.unref === 'function' ? child.unref.bind(child) : null;
          const origChildRef = typeof child.ref === 'function' ? child.ref.bind(child) : null;
          child.unref = function unref() {
            if (origChildUnref) origChildUnref();
            if (ipcServer && typeof ipcServer.unref === 'function') ipcServer.unref();
            if (ipcSocket && typeof ipcSocket.unref === 'function') ipcSocket.unref();
          };
          child.ref = function ref() {
            if (origChildRef) origChildRef();
            if (ipcServer && typeof ipcServer.ref === 'function') ipcServer.ref();
            if (ipcSocket && typeof ipcSocket.ref === 'function') ipcSocket.ref();
          };
          child.disconnect = function disconnect() {
            if (!ipcConnected) {
              throw cpErr('ERR_IPC_DISCONNECTED', 'IPC channel is already disconnected', Error);
            }
            ipcConnected = false;
            if (ipcSocket) { try { ipcSocket.end(); } catch {} ipcSocket = null; }
            cleanupSock();
            const sched = (globalThis.process && typeof globalThis.process.nextTick === 'function') ? globalThis.process.nextTick : queueMicrotask;
            sched(() => child.emit('disconnect'));
          };
        }
        return child;
      };
    }
  }


  if (ChildProcessProtoTarget && out.ChildProcess) {
    const srcProto = out.ChildProcess.prototype;
    const dstProto = ChildProcessProtoTarget.prototype;
    for (const k of Reflect.ownKeys(srcProto)) {
      if (k === 'constructor') continue;
      const d = Object.getOwnPropertyDescriptor(srcProto, k);
      if (d) Object.defineProperty(dstProto, k, d);
    }
  }
  return out;
};
